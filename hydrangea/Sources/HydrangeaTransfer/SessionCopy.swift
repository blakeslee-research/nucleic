import Foundation
import HydrangeaProtocol

enum TransferItemIdentity: Hashable, Sendable {
    case legacy(TransferItemKind)
    case backendPayload(String)

    var kind: TransferItemKind {
        switch self {
        case .legacy(let kind): kind
        case .backendPayload: .backendPayload
        }
    }
    var itemID: String? {
        if case .backendPayload(let itemID) = self { itemID } else { nil }
    }
}

/// One staged transfer item on disk. The source copy owns only DTO identities and file URLs.
struct StagedTransferItem: Sendable {
    let identity: TransferItemIdentity
    let url: URL
    let byteCount: Int
    let sha256: String
    let chunkCount: Int

    var legacyDescriptor: TransferItemDescriptor {
        TransferItemDescriptor(
            kind: identity.kind, byteCount: byteCount, sha256: sha256, chunkCount: chunkCount)
    }
}

/// A source-side staged copy. No live app session/project/worktree/manager crosses this boundary;
/// all app state was frozen into `TransferSourceLease` before construction.
public final class SessionHydrangeaCopy: @unchecked Sendable {
    public let transferID: String
    public let offer: TransferOffer
    let stagingDir: URL
    let lease: TransferSourceLease
    private let repository: any HydrangeaTransferRepository
    private var stagedItems: [TransferItemIdentity: StagedTransferItem]

    private init(
        lease: TransferSourceLease, offer: TransferOffer, stagingDir: URL,
        stagedItems: [TransferItemIdentity: StagedTransferItem],
        repository: any HydrangeaTransferRepository
    ) {
        transferID = lease.transferID; self.lease = lease; self.offer = offer
        self.stagingDir = stagingDir; self.stagedItems = stagedItems; self.repository = repository
    }

    public static func prepare(
        lease: TransferSourceLease, repository: any HydrangeaTransferRepository,
        evacuation: HydrangeaEvacuationContext? = nil,
        stepCheckpoint: AgentStepCheckpoint? = nil,
        extraPayloads: [TransferBackendPayloadSource] = [],
        traceHead: HydrangeaHead? = nil
    ) throws -> SessionHydrangeaCopy {
        let stagingDir = lease.stagingRoot.appendingPathComponent(lease.transferID, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        var items: [TransferItemIdentity: StagedTransferItem] = [:]
        let transcriptURL = stagingDir.appendingPathComponent("transcript.jsonl")
        try copyItem(from: lease.payloads.transcript.sourceURL, to: transcriptURL)
        let transcript = try makeItem(identity: .legacy(.transcript), url: transcriptURL)
        items[transcript.identity] = transcript

        var descriptors: [TransferBackendPayloadDescriptor] = []
        var restoresBackendSession = false
        // A step handoff's extra payloads (B2) ride beside the lease's inventory; an item ID
        // already in the inventory keeps the inventory's copy.
        let inventoryIDs = Set(lease.payloads.backendPayloads.map(\.itemID))
        let sources = lease.payloads.backendPayloads
            + extraPayloads.filter { !inventoryIDs.contains($0.itemID) }
        for source in sources.sorted(by: { $0.itemID < $1.itemID }) {
            guard SessionTransferImporter.isSafeOpaqueItemID(source.itemID),
                  source.payloadVersion > 0, source.metadata.count <= 64 * 1024,
                  FileManager.default.fileExists(atPath: source.sourceURL.path)
            else { continue }
            let destination = stagingDir.appendingPathComponent("backend-\(source.itemID).payload")
            guard (try? copyItem(from: source.sourceURL, to: destination)) != nil,
                  let item = try? makeItem(identity: .backendPayload(source.itemID), url: destination)
            else { continue }
            items[item.identity] = item
            descriptors.append(TransferBackendPayloadDescriptor(
                itemID: source.itemID, backendID: source.backendID,
                payloadVersion: source.payloadVersion, metadata: source.metadata,
                restoresBackendSession: source.restoresBackendSession,
                byteCount: item.byteCount, sha256: item.sha256, chunkCount: item.chunkCount))
            restoresBackendSession = restoresBackendSession || source.restoresBackendSession
        }

        let sourceRecord = lease.record
        let record = SessionTransferRecord(
            sessionID: sourceRecord.sessionID, backend: sourceRecord.backend,
            backendSessionID: restoresBackendSession ? sourceRecord.backendSessionID : nil,
            title: sourceRecord.title, branch: sourceRecord.branch, baseSHA: sourceRecord.baseSHA,
            model: sourceRecord.model, effort: sourceRecord.effort, lastSeq: sourceRecord.lastSeq,
            createdAt: sourceRecord.createdAt,
            hydrangeaOriginDeviceID: sourceRecord.hydrangeaOriginDeviceID,
            ownerGeneration: sourceRecord.ownerGeneration,
            fastMode: sourceRecord.fastMode)
        let offer = TransferOffer(
            transferID: lease.transferID, record: record, project: lease.project,
            transcriptHeaderVersion: lease.payloads.transcript.headerVersion,
            availableBaseSHAs: lease.worktree.availableBaseSHAs,
            knownItems: [transcript.legacyDescriptor], backendPayloadItems: descriptors,
            evacuation: evacuation, stepCheckpoint: stepCheckpoint, traceHead: traceHead)
        return SessionHydrangeaCopy(
            lease: lease, offer: offer, stagingDir: stagingDir,
            stagedItems: items, repository: repository)
    }

    @discardableResult
    public func buildBundle(haveSHAs: [String]) async throws -> TransferItemDescriptor {
        let bundleURL = stagingDir.appendingPathComponent("session.bundle")
        _ = try await repository.createBundle(TransferBundleRequest(
            transferID: transferID, projectRoot: lease.worktree.projectRoot,
            worktree: lease.worktree.worktree, branch: lease.worktree.branch,
            haveSHAs: haveSHAs, destinationURL: bundleURL))
        let item = try Self.makeItem(identity: .legacy(.bundle), url: bundleURL)
        stagedItems[item.identity] = item
        return item.legacyDescriptor
    }

    func item(_ identity: TransferItemIdentity) -> StagedTransferItem? { stagedItems[identity] }

    var streamOrder: [TransferItemIdentity] {
        var result: [TransferItemIdentity] = [.legacy(.bundle), .legacy(.transcript)]
            .filter { stagedItems[$0] != nil }
        result += stagedItems.keys.compactMap { identity -> String? in
            if case .backendPayload(let itemID) = identity { itemID } else { nil }
        }.sorted().map(TransferItemIdentity.backendPayload)
        return result
    }

    public func cleanup() { try? FileManager.default.removeItem(at: stagingDir) }

    /// The source (the canonical transcript, a native transcript) is a name an agent can replace:
    /// it is opened without following a link or blocking on a FIFO, and streamed into the
    /// staging copy (``TransferTranscriptFile/copy(from:to:)``). A refused source throws, as an
    /// unreadable one did.
    private static func copyItem(from source: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        try TransferTranscriptFile.copy(from: source, to: destination)
    }

    private static func makeItem(
        identity: TransferItemIdentity, url: URL
    ) throws -> StagedTransferItem {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let sha256 = try TransferHash.sha256Hex(ofFileAt: url)
        let chunkCount = max(1, (byteCount + TransferChunk.maxDataBytes - 1) / TransferChunk.maxDataBytes)
        return StagedTransferItem(
            identity: identity, url: url, byteCount: byteCount,
            sha256: sha256, chunkCount: chunkCount)
    }
}
