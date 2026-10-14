import Foundation
import HydrangeaCore
import HydrangeaProtocol
import Testing

@testable import HydrangeaTransfer

/// C3 N6: a move carries the session's trace head (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.9).
/// The source asks its hook once the lease is held and puts the answer on the offer; the destination
/// engine hands the offered head to its adopt hook only once the move has committed; an offer
/// without a head is byte-for-byte the offer it always was.
@Suite struct TraceHeadTransferTests {
    private typealias Harness = SessionTransferTests
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let sessionID = SessionID(rawValue: "s1")
    private static let project = UUID(uuidString: "C3C3C3C3-2222-4000-8000-00000000C3C3")!

    private static let head = HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: project, stream: .trace, sessionID: sessionID.rawValue),
        manifestID: "manifest-7", ownerGeneration: 2, snapshotSeq: 5)

    private struct Fixture {
        let root: URL
        let transcript: URL
        let sourceWorktree: URL
        let project: TransferDestinationProject
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-transfer-trace-\(UUID().uuidString)")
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
                title: "Traced", branch: "nucleic/traced", baseSHA: "base",
                model: "claude-opus", effort: "high", lastSeq: 1, createdAt: now),
            project: ProjectDescriptor(
                projectID: f.project.projectID, name: "portable", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: f.root.appendingPathComponent("source/repository"),
                worktree: f.sourceWorktree, branch: "nucleic/traced",
                baseSHA: "base", branchTipSHA: "tip", availableBaseSHAs: ["base", "tip"]),
            payloads: TransferPayloadInventory(
                transcript: TransferTranscriptSource(sourceURL: f.transcript, headerVersion: 1),
                backendPayloads: []),
            stagingRoot: f.root.appendingPathComponent("source/staging"),
            quiesce: TransferSourceQuiesceProof(
                leaseID: leaseID, sessionID: Self.sessionID, reservedAt: now, detachedAt: now,
                committedAt: now, committedHeadSHA: "tip", disposition: .committedWithoutMerge))
    }

    private func destinationEngine(
        _ f: Fixture, delegate: Harness.Delegate, persistence: Harness.Persistence,
        adopted: AdoptionLog?
    ) -> HydrangeaTransferEngine {
        let adopt: (@Sendable (SessionID, HydrangeaHead) async -> Void)? = adopted.map {
            (log: AdoptionLog) -> (@Sendable (SessionID, HydrangeaHead) async -> Void) in
            { @Sendable sessionID, head in await log.record(sessionID, head) }
        }
        return HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: delegate, persistence: persistence, repository: Harness.Repository(),
            transport: ClosureHydrangeaTransferTransport(open: { _ in nil }),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(),
            claimProjection: NoopHydrangeaTransferClaimProjection(),
            stagingRoot: f.root.appendingPathComponent("destination/staging"),
            now: { self.now }, traceAdopt: adopt))
    }

    /// One move through a source engine to a loopback importer.
    private func move(
        _ f: Fixture, transferID: String, traceHandoff: TransferSourceTraceHandoffProvider?
    ) async throws -> Harness.Loopback {
        let channel = Harness.Loopback(SessionTransferImporter(
            persistence: Harness.Persistence(), repository: Harness.Repository(),
            payloadDelegate: Harness.Delegate(project: f.project),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            stagingRoot: f.root.appendingPathComponent("destination/staging"), now: { self.now }))
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Harness.Delegate(lease: lease(f, transferID)),
            persistence: Harness.Persistence(), repository: Harness.Repository(),
            transport: ClosureHydrangeaTransferTransport(open: { _ in
                HydrangeaTransferTransportHandle(channel: channel, close: {})
            }),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(),
            claimProjection: NoopHydrangeaTransferClaimProjection(),
            stagingRoot: f.root.appendingPathComponent("source/engine-staging"),
            now: { self.now }, makeTransferID: { transferID }, traceHandoff: traceHandoff))
        let result = try await engine.transfer(
            TransferRequest(sessionID: Self.sessionID, destinationDeviceID: "host-B"))
        guard case .committed = result else {
            Issue.record("expected committed")
            return channel
        }
        return channel
    }

    // MARK: Source

    @Test func theSourceSealsInsideTheLeaseAndTheHeadRidesOnTheOffer() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let asked = AdoptionLog()
        let channel = try await move(
            f, transferID: "traced",
            traceHandoff: { lease in
                await asked.ask(lease.transferID)
                return Self.head
            })
        #expect(await asked.asked == ["traced"])
        #expect(channel.offer?.traceHead == Self.head)
    }

    @Test func aHookThatAnswersNilSendsTheOfferItAlwaysSent() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let channel = try await move(f, transferID: "no-trace", traceHandoff: { _ in nil })
        #expect(channel.offer?.traceHead == nil)
        let bare = try await move(f, transferID: "no-hook", traceHandoff: nil)
        #expect(bare.offer?.traceHead == nil)
        // Neither offer names the key, so its bytes are what they were before the field existed.
        for offer in [channel.offer, bare.offer].compactMap({ $0 }) {
            let object = try #require(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(offer)) as? [String: Any])
            #expect(!object.keys.contains("traceHead"))
        }
    }

    // MARK: Destination

    private func stage(
        _ f: Fixture, transferID: String, head: HydrangeaHead?
    ) async throws -> SessionHydrangeaCopy {
        try SessionHydrangeaCopy.prepare(
            lease: lease(f, transferID), repository: Harness.Repository(), traceHead: head)
    }

    private func deliver(
        _ copy: SessionHydrangeaCopy, to engine: HydrangeaTransferEngine, transferID: String
    ) async throws -> [HostMsg] {
        let replies = await engine.receiveOffer(copy.offer, from: "host-A")
        guard case .transferAccept(let accept)? = replies.first else {
            Issue.record("expected accept, got \(replies)")
            return replies
        }
        _ = try await copy.buildBundle(haveSHAs: accept.haveSHAs)
        for identity in copy.streamOrder {
            guard let item = copy.item(identity) else { continue }
            let data = try Data(contentsOf: item.url)
            for index in 0..<item.chunkCount {
                let lower = index * TransferChunk.maxDataBytes
                let upper = min(lower + TransferChunk.maxDataBytes, data.count)
                _ = await engine.receiveChunk(TransferChunk(
                    transferID: transferID, kind: identity.kind, chunkIndex: index,
                    chunkCount: item.chunkCount, sha256: item.sha256,
                    data: data.subdata(in: lower..<upper), itemID: identity.itemID))
            }
        }
        return replies
    }

    @Test func theDestinationAdoptsTheHeadOnlyOnceTheMoveCommits() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let log = AdoptionLog()
        let engine = destinationEngine(
            f, delegate: Harness.Delegate(project: f.project), persistence: Harness.Persistence(),
            adopted: log)
        let copy = try await stage(f, transferID: "arrives", head: Self.head)
        defer { copy.cleanup() }
        _ = try await deliver(copy, to: engine, transferID: "arrives")
        // Staged and ready, but the source has not committed: nothing is adopted yet.
        #expect(await log.adoptions.isEmpty)
        let committed = await engine.receiveCommit("arrives")
        #expect(committed.contains { if case .transferCommitted = $0 { true } else { false } })
        #expect(await log.adoptions.map(\.0) == [Self.sessionID])
        #expect(await log.adoptions.map(\.1) == [Self.head])
        // A repeated commit does not adopt twice.
        _ = await engine.receiveCommit("arrives")
        #expect(await log.adoptions.count == 1)
    }

    @Test func aCancelledMoveAdoptsNothing() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let log = AdoptionLog()
        let engine = destinationEngine(
            f, delegate: Harness.Delegate(project: f.project), persistence: Harness.Persistence(),
            adopted: log)
        let copy = try await stage(f, transferID: "cancelled", head: Self.head)
        defer { copy.cleanup() }
        _ = try await deliver(copy, to: engine, transferID: "cancelled")
        await engine.receiveCancel("cancelled")
        _ = await engine.receiveCommit("cancelled")
        #expect(await log.adoptions.isEmpty)
    }

    @Test func anOfferWithoutAHeadAdoptsNothing() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let log = AdoptionLog()
        let engine = destinationEngine(
            f, delegate: Harness.Delegate(project: f.project), persistence: Harness.Persistence(),
            adopted: log)
        let copy = try await stage(f, transferID: "plain", head: nil)
        defer { copy.cleanup() }
        _ = try await deliver(copy, to: engine, transferID: "plain")
        _ = await engine.receiveCommit("plain")
        #expect(await log.adoptions.isEmpty)
    }

    // MARK: The offer's bytes

    @Test func anOfferFromAnOlderBuildDecodesAndReEncodesByteIdentically() throws {
        let f = try fixture(); defer { f.cleanup() }
        let copy = try SessionHydrangeaCopy.prepare(
            lease: lease(f, "old"), repository: Harness.Repository())
        defer { copy.cleanup() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(copy.offer)
        let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(object["traceHead"] == nil)
        let decoded = try JSONDecoder().decode(TransferOffer.self, from: bytes)
        #expect(decoded.traceHead == nil)
        #expect(try encoder.encode(decoded) == bytes)

        // A head round-trips, and a malformed one drops only itself.
        let with = try SessionHydrangeaCopy.prepare(
            lease: lease(f, "new"), repository: Harness.Repository(), traceHead: Self.head)
        defer { with.cleanup() }
        let withBytes = try encoder.encode(with.offer)
        #expect(try JSONDecoder().decode(TransferOffer.self, from: withBytes).traceHead == Self.head)
        var broken = try #require(JSONSerialization.jsonObject(with: withBytes) as? [String: Any])
        broken["traceHead"] = "not-a-head"
        let survivor = try JSONDecoder().decode(
            TransferOffer.self, from: JSONSerialization.data(withJSONObject: broken))
        #expect(survivor.traceHead == nil && survivor.transferID == "new")
    }
}

private actor AdoptionLog {
    private(set) var asked: [String] = []
    private(set) var adoptions: [(SessionID, HydrangeaHead)] = []
    func ask(_ transferID: String) { asked.append(transferID) }
    func record(_ sessionID: SessionID, _ head: HydrangeaHead) { adoptions.append((sessionID, head)) }
}
