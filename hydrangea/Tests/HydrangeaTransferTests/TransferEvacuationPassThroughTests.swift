import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

/// The evacuation context and the step checkpoint travel from the source's request to the
/// destination's activation (B1 plan N3; platform plan B2's hook): the engine copies the request's
/// context onto the offer, asks the source-side hook for a checkpoint once the lease is held, and
/// the importer keeps both with the staged arrival so activation reports them, after a relaunch
/// too. With neither set, nothing changes.
@Suite struct TransferEvacuationPassThroughTests {
    private typealias Harness = SessionTransferTests
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let sessionID = SessionID(rawValue: "s1")

    private static let context = HydrangeaEvacuationContext(
        evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"), reason: .userRequested,
        sourceHostName: "Laptop")

    private static let checkpoint = AgentStepCheckpoint(
        sessionID: sessionID, backend: .claudeCode,
        turn: .init(turnIndex: 3, nativeTurnID: nil), stepIndex: 1,
        native: .init(
            backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
            boundary: .claudeDeferMarker(toolUseID: "toolu_1")),
        pendingToolCall: nil, pendingApprovals: [],
        worktree: .init(
            path: "/work", branch: "nucleic/portable-transfer", headCommit: nil,
            uncommittedDigest: nil),
        resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))

    private struct Fixture {
        let root: URL
        let transcript: URL
        let sourceWorktree: URL
        let project: TransferDestinationProject
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-transfer-evacuation-\(UUID().uuidString)")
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
            version: 1, sessionID: Self.sessionID, backend: .claudeCode,
            backendSessionID: "native-1", worktree: worktree.path, model: "claude-opus",
            nativeTranscriptPath: nil, createdAt: now, revertEpoch: 4))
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
                sessionID: Self.sessionID, backend: .claudeCode, backendSessionID: "native-1",
                title: "Evacuee", branch: "nucleic/portable-transfer", baseSHA: "base",
                model: "claude-opus", effort: "high", lastSeq: 1, createdAt: now),
            project: ProjectDescriptor(
                projectID: f.project.projectID, name: "portable", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: f.root.appendingPathComponent("source/repository"),
                worktree: f.sourceWorktree, branch: "nucleic/portable-transfer",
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

    /// One move through the engine, source to destination over a loopback channel.
    private func move(
        _ f: Fixture, transferID: String, evacuation: HydrangeaEvacuationContext?,
        stepCheckpoint: TransferSourceStepCheckpointProvider?,
        destination: Harness.Delegate, destinationPersistence: Harness.Persistence
    ) async throws -> Harness.Loopback {
        let value = lease(f, transferID)
        let channel = Harness.Loopback(importer(f, destinationPersistence, destination))
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Harness.Delegate(lease: value), persistence: Harness.Persistence(),
            repository: Harness.Repository(),
            transport: ClosureHydrangeaTransferTransport(open: { _ in
                HydrangeaTransferTransportHandle(channel: channel, close: {})
            }),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(),
            claimProjection: NoopHydrangeaTransferClaimProjection(),
            stagingRoot: f.root.appendingPathComponent("destination/staging"),
            now: { self.now }, makeTransferID: { transferID }))
        let result = try await engine.transfer(
            TransferRequest(
                sessionID: Self.sessionID, destinationDeviceID: "host-B", evacuation: evacuation),
            stepCheckpoint: stepCheckpoint)
        guard case .committed = result else {
            Issue.record("expected committed")
            return channel
        }
        return channel
    }

    @Test func theContextAndTheCheckpointReachTheDestinationsActivation() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Harness.Delegate(project: f.project)
        let persistence = Harness.Persistence()
        let asked = LeaseLog()
        let channel = try await move(
            f, transferID: "evacuated", evacuation: Self.context,
            stepCheckpoint: { lease in
                await asked.record(lease.transferID)
                return Self.checkpoint
            },
            destination: destination, destinationPersistence: persistence)

        // The source asked once, with the lease held, and both fields rode on the offer.
        #expect(await asked.transferIDs == ["evacuated"])
        #expect(channel.offer?.evacuation == Self.context)
        #expect(channel.offer?.stepCheckpoint == Self.checkpoint)
        // The app's activation callback and the durable activation both carry them.
        let activation = try #require(await destination.activations.first)
        #expect(activation.evacuation == Self.context)
        #expect(activation.stepCheckpoint == Self.checkpoint)
        #expect(await persistence.activations.first?.evacuation == Self.context)
    }

    @Test func anOrdinaryMoveIsUnchanged() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Harness.Delegate(project: f.project)
        let channel = try await move(
            f, transferID: "ordinary", evacuation: nil, stepCheckpoint: nil,
            destination: destination, destinationPersistence: Harness.Persistence())
        #expect(channel.offer?.evacuation == nil)
        #expect(channel.offer?.stepCheckpoint == nil)
        let activation = try #require(await destination.activations.first)
        #expect(activation.evacuation == nil)
        #expect(activation.stepCheckpoint == nil)
        // The staged manifest writes neither key, so its bytes are what they were before.
        let keys = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(activation.manifest)) as? [String: Any]).keys
        #expect(!keys.contains("evacuation"))
        #expect(!keys.contains("stepCheckpoint"))
    }

    @Test func aHookThatAnswersNilSendsAQuiescentOffer() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Harness.Delegate(project: f.project)
        let channel = try await move(
            f, transferID: "quiescent", evacuation: Self.context, stepCheckpoint: { _ in nil },
            destination: destination, destinationPersistence: Harness.Persistence())
        #expect(channel.offer?.evacuation == Self.context)
        #expect(channel.offer?.stepCheckpoint == nil)
        #expect(await destination.activations.first?.stepCheckpoint == nil)
    }

    /// A staged arrival activated after a relaunch reads the context back from its manifest.
    @Test func aRecoveredArrivalStillCarriesTheContext() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "recovered")
        let destination = Harness.Delegate(project: f.project)
        let persistence = Harness.Persistence()
        let repository = Harness.Repository()
        let staging = f.root.appendingPathComponent("destination/staging")
        let first = SessionTransferImporter(
            persistence: persistence, repository: repository, payloadDelegate: destination,
            mirrorSource: EmptyHydrangeaTransferMirrorSource(), stagingRoot: staging,
            now: { self.now })
        let copy = try SessionHydrangeaCopy.prepare(
            lease: value, repository: repository, evacuation: Self.context,
            stepCheckpoint: Self.checkpoint)
        defer { copy.cleanup() }
        guard case .transferAccept(let accept) =
                await first.receiveOffer(copy.offer, from: "host-A").first
        else {
            Issue.record("expected accept")
            return
        }
        _ = try await copy.buildBundle(haveSHAs: accept.haveSHAs)
        for identity in copy.streamOrder {
            guard let item = copy.item(identity) else { continue }
            let data = try Data(contentsOf: item.url)
            for index in 0..<item.chunkCount {
                let lower = index * TransferChunk.maxDataBytes
                let upper = min(lower + TransferChunk.maxDataBytes, data.count)
                _ = await first.receiveChunk(TransferChunk(
                    transferID: value.transferID, kind: identity.kind, chunkIndex: index,
                    chunkCount: item.chunkCount, sha256: item.sha256,
                    data: data.subdata(in: lower..<upper), itemID: identity.itemID))
            }
        }

        // A new process: the staged manifest on disk is all that is left.
        let relaunched = SessionTransferImporter(
            persistence: persistence, repository: repository, payloadDelegate: destination,
            mirrorSource: EmptyHydrangeaTransferMirrorSource(), stagingRoot: staging,
            now: { self.now })
        let stranded = await relaunched.recoverableInboundTransfers()
        #expect(stranded.first?.manifest.evacuation == Self.context)
        let activation = try #require(
            try await relaunched.activateRecoveredTransfer(value.transferID))
        #expect(activation.evacuation == Self.context)
        #expect(activation.stepCheckpoint == Self.checkpoint)
    }

    @Test func aManifestFromAnOlderBuildDecodesWithoutEitherField() throws {
        let manifest = TransferStagedSessionManifest(
            transferID: "t", sourceDeviceID: "host-A",
            record: SessionTransferRecord(
                sessionID: Self.sessionID, backend: .claudeCode, backendSessionID: nil,
                title: "Old", branch: "nucleic/old", baseSHA: "base", model: nil, effort: nil,
                lastSeq: 0, createdAt: now),
            project: TransferDestinationProject(
                projectID: ProjectID(rawValue: "p"), root: URL(fileURLWithPath: "/r"),
                defaultBranch: "main", worktreeBase: URL(fileURLWithPath: "/w"),
                transcriptsRoot: URL(fileURLWithPath: "/t")),
            worktree: TransferStagedWorktree(
                path: URL(fileURLWithPath: "/w/old"), branch: "nucleic/old", baseSHA: "base"),
            transcriptURL: URL(fileURLWithPath: "/t/old.jsonl"), payloads: [],
            effectiveBackendSessionID: nil, nativeTranscriptPath: nil, revertEpoch: 0,
            stagedAt: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(manifest)) as? [String: Any])
        #expect(object["evacuation"] == nil)
        // A malformed context drops only that field.
        object["evacuation"] = "not-a-context"
        let decoded = try JSONDecoder().decode(
            TransferStagedSessionManifest.self,
            from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded == manifest)
    }
}

private actor LeaseLog {
    private(set) var transferIDs: [String] = []
    func record(_ transferID: String) { transferIDs.append(transferID) }
}
