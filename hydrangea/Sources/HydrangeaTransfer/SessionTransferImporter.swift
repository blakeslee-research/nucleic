import Foundation
import HydrangeaProtocol

/// A transcript file's header (line 0), as an arrival rewrites it for its new worktree. Package
/// access so session resuscitation places a mirrored transcript exactly as a transfer does.
package struct TransferTranscriptHeader: Codable, Sendable, Equatable {
    static let maxSupported = 1

    let version: Int
    let sessionID: SessionID
    let backend: BackendID
    package var backendSessionID: String?
    let worktree: WorktreePath
    let model: String?
    let nativeTranscriptPath: String?
    let createdAt: Date
    package var revertEpoch: UInt64?

    package static func read(from url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        let line = data.firstIndex(of: 0x0A).map { data[..<$0] } ?? data[...]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: Data(line))
    }

    package func replacingDestination(
        worktree: WorktreePath, nativeTranscriptPath: String?, backendSessionID: String?
    ) -> Self {
        Self(
            version: version, sessionID: sessionID, backend: backend,
            backendSessionID: backendSessionID, worktree: worktree, model: model,
            nativeTranscriptPath: nativeTranscriptPath, createdAt: createdAt,
            revertEpoch: revertEpoch)
    }

    package func rewriteFile(at url: URL) throws {
        let existing = try Data(contentsOf: url)
        let body = existing.firstIndex(of: 0x0A)
            .map { existing.subdata(in: existing.index(after: $0)..<existing.endIndex) } ?? Data()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var output = try encoder.encode(self)
        output.append(0x0A)
        output.append(body)
        try output.write(to: url, options: .atomic)
    }
}


/// Destination-side DTO importer. It resolves projects and all opaque destinations exactly once
/// at offer acceptance, stages only inert DTO state, and invokes app activation/discard at edges.
public actor SessionTransferImporter {
    private struct PayloadPlan: Sendable {
        let descriptor: TransferBackendPayloadDescriptor
        let wireIdentity: TransferItemIdentity
        let disposition: TransferPayloadDestinationDisposition
        let destinationURL: URL?
    }

    private final class Staging {
        let offer: TransferOffer
        let project: TransferDestinationProject
        let sourceDeviceID: String
        let dir: URL
        let legacyDialect: Bool
        let haveSHAs: [String]
        let payloadPlans: [String: PayloadPlan]
        let skippedPayloadItemIDs: [String]
        var expected: Set<TransferItemIdentity>
        var received: [TransferItemIdentity: Int] = [:]
        var chunkCounts: [TransferItemIdentity: Int] = [:]
        var itemHashes: [TransferItemIdentity: String] = [:]
        var handles: [TransferItemIdentity: FileHandle] = [:]
        var complete: Set<TransferItemIdentity> = []
        var manifest: TransferStagedSessionManifest?

        init(
            offer: TransferOffer, project: TransferDestinationProject, sourceDeviceID: String,
            dir: URL, legacyDialect: Bool, haveSHAs: [String],
            payloadPlans: [String: PayloadPlan], skippedPayloadItemIDs: [String]
        ) {
            self.offer = offer; self.project = project; self.sourceDeviceID = sourceDeviceID
            self.dir = dir; self.legacyDialect = legacyDialect; self.haveSHAs = haveSHAs
            self.payloadPlans = payloadPlans; self.skippedPayloadItemIDs = skippedPayloadItemIDs
            var expected = Set(offer.knownItems.map { TransferItemIdentity.legacy($0.kind) })
            expected.insert(.legacy(.bundle))
            for plan in payloadPlans.values where plan.disposition == .receive {
                expected.insert(plan.wireIdentity)
            }
            if legacyDialect,
               payloadPlans["nativeTranscript"]?.disposition != .receive {
                expected.remove(.legacy(.nativeTranscript))
            }
            self.expected = expected
        }
    }

    private let persistence: any HydrangeaTransferPersistence
    private let repository: any HydrangeaTransferRepository
    private let payloadDelegate: (any HydrangeaTransferPayloadDelegate)?
    private let mirrorSource: any HydrangeaTransferMirrorSource
    private let stagingRoot: URL
    private let now: @Sendable () -> Date
    private var staging: [String: Staging] = [:]

    init(
        persistence: any HydrangeaTransferPersistence,
        repository: any HydrangeaTransferRepository,
        payloadDelegate: (any HydrangeaTransferPayloadDelegate)?,
        mirrorSource: (any HydrangeaTransferMirrorSource)? = nil,
        stagingRoot: URL, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistence = persistence; self.repository = repository
        self.payloadDelegate = payloadDelegate
        self.mirrorSource = mirrorSource ?? EmptyHydrangeaTransferMirrorSource()
        self.stagingRoot = stagingRoot; self.now = now
    }

    // MARK: Offer

    public func receiveOffer(_ offer: TransferOffer, from deviceID: String) async -> [HostMsg] {
        func reject(_ reason: TransferRejectReason, _ message: String? = nil) -> [HostMsg] {
            [.transferReject(TransferReject(transferID: offer.transferID, reason: reason, message: message))]
        }
        guard let payloadDelegate else { return reject(.transferUnavailable) }
        guard offer.formatVersion <= SessionTransferFormat.version else { return reject(.unsupportedFormat) }
        guard offer.transcriptHeaderVersion <= TransferTranscriptHeader.maxSupported else {
            return reject(.versionMismatch)
        }

        let legacyDialect = offer.formatVersion < SessionTransferFormat.version
        let allowedLegacyKinds = offer.knownItems.allSatisfy {
            $0.kind == .transcript || (legacyDialect && $0.kind == .nativeTranscript)
        }
        guard allowedLegacyKinds, legacyDialect ? offer.backendPayloadItems.isEmpty : true else {
            return reject(.verificationFailed, "Unsupported transfer item kind.")
        }
        guard validateDescriptors(offer.backendPayloadItems) else {
            return reject(.verificationFailed, "Invalid backend payload descriptor.")
        }
        guard Self.isSafePathComponent(offer.transferID),
              Self.isSafePathComponent(offer.record.sessionID.rawValue),
              Self.isSafeBranch(offer.record.branch),
              offer.record.backendSessionID.map(Self.isSafePathComponent) ?? true
        else { return reject(.verificationFailed, "Rejected an unsafe identifier in the transfer.") }

        if let existing = staging[offer.transferID] {
            guard existing.offer == offer, existing.sourceDeviceID == deviceID else {
                return reject(.verificationFailed, "Transfer offer changed while resuming.")
            }
            return [.transferAccept(accept(for: existing))]
        }

        let project: TransferDestinationProject
        switch await payloadDelegate.resolveTransferDestinationProject(TransferDestinationProjectRequest(
            transferID: offer.transferID, sourceDeviceID: deviceID, descriptor: offer.project)) {
        case .resolved(let value): project = value
        case .projectNotFound: return reject(.projectNotFound)
        }
        let repositoryFacts = await repository.destinationFacts(TransferDestinationRepositoryRequest(
            projectRoot: project.root, branch: offer.record.branch,
            availableBaseSHAs: offer.availableBaseSHAs))
        if repositoryFacts.branchExists { return reject(.branchCollision) }
        if (try? await persistence.activeTransfer(sessionID: offer.record.sessionID)) != nil {
            return reject(.alreadyTransferring)
        }

        let slug = String(offer.record.branch.dropFirst("nucleic/".count))
        let destinationWorktree = project.worktreeBase.appendingPathComponent(slug, isDirectory: true)
        var descriptors = offer.backendPayloadItems
        var wireIdentityByItemID = Dictionary(uniqueKeysWithValues:
            descriptors.map { ($0.itemID, TransferItemIdentity.backendPayload($0.itemID)) })
        if legacyDialect,
           let native = offer.knownItems.first(where: { $0.kind == .nativeTranscript }) {
            let descriptor = TransferBackendPayloadDescriptor(
                itemID: "nativeTranscript", backendID: offer.record.backend, payloadVersion: 1,
                metadata: Data(), restoresBackendSession: true, byteCount: native.byteCount,
                sha256: native.sha256, chunkCount: native.chunkCount)
            descriptors = [descriptor]
            wireIdentityByItemID[descriptor.itemID] = .legacy(.nativeTranscript)
        }

        let result = await payloadDelegate.resolveTransferPayloadDestinations(
            TransferPayloadDestinationBatchRequest(
                transferID: offer.transferID, sourceDeviceID: deviceID, record: offer.record,
                project: project, worktree: destinationWorktree, items: descriptors))
        let decisions = Dictionary(uniqueKeysWithValues: result.decisions.map { ($0.itemID, $0) })
        var plans: [String: PayloadPlan] = [:]
        var skipped: [String] = []
        for descriptor in descriptors.sorted(by: { $0.itemID < $1.itemID }) {
            let decision = decisions[descriptor.itemID]
            let receive = decision?.disposition == .receive && decision?.destinationURL != nil
            let disposition: TransferPayloadDestinationDisposition = receive ? .receive : .skip
            if disposition == .skip { skipped.append(descriptor.itemID) }
            plans[descriptor.itemID] = PayloadPlan(
                descriptor: descriptor,
                wireIdentity: wireIdentityByItemID[descriptor.itemID] ?? .backendPayload(descriptor.itemID),
                disposition: disposition, destinationURL: receive ? decision?.destinationURL : nil)
        }

        let lock = SessionTransferLock(
            transferID: offer.transferID, sessionID: offer.record.sessionID, direction: .inbound,
            peerDeviceID: deviceID, state: .staging, createdAt: now(), updatedAt: now())
        do { try await persistence.beginTransfer(lock) }
        catch { return reject(.alreadyTransferring) }

        let dir = stagingRoot.appendingPathComponent(offer.transferID, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch {
            try? await persistence.clearTransfer(transferID: offer.transferID)
            return reject(.internalError, "Couldn't create staging directory.")
        }
        let entry = Staging(
            offer: offer, project: project, sourceDeviceID: deviceID, dir: dir,
            legacyDialect: legacyDialect, haveSHAs: repositoryFacts.presentSHAs,
            payloadPlans: plans, skippedPayloadItemIDs: skipped)
        staging[offer.transferID] = entry
        await adoptMirroredTranscript(entry)
        return [.transferAccept(accept(for: entry))]
    }

    private func accept(for entry: Staging) -> TransferAccept {
        var legacyResume: [TransferItemKind: Int] = [:]
        var backendResume: [TransferBackendPayloadResume] = []
        for identity in entry.expected {
            switch identity {
            case .legacy(let kind): legacyResume[kind] = entry.received[identity] ?? 0
            case .backendPayload(let itemID):
                if !entry.legacyDialect {
                    backendResume.append(TransferBackendPayloadResume(
                        itemID: itemID, nextChunkIndex: entry.received[identity] ?? 0))
                }
            }
        }
        var completeLegacy = entry.complete.compactMap { identity -> TransferItemKind? in
            if case .legacy(let kind) = identity { kind } else { nil }
        }
        // A v1 reply has no opaque skip list. Mark a deliberately skipped legacy native item as
        // already held so the old source omits it, while keeping every v2-only reply field empty.
        if entry.legacyDialect,
           entry.payloadPlans["nativeTranscript"]?.disposition == .skip {
            completeLegacy.append(.nativeTranscript)
        }
        completeLegacy = Array(Set(completeLegacy)).sorted { $0.rawValue < $1.rawValue }
        return TransferAccept(
            transferID: entry.offer.transferID, resolvedProjectID: entry.project.projectID,
            haveSHAs: entry.haveSHAs, resumeFrom: legacyResume,
            alreadyHaveItems: completeLegacy,
            backendPayloadResume: entry.legacyDialect ? [] : backendResume.sorted { $0.itemID < $1.itemID },
            skippedBackendPayloadItemIDs: entry.legacyDialect ? [] : entry.skippedPayloadItemIDs)
    }

    private func adoptMirroredTranscript(_ entry: Staging) async {
        let identity = TransferItemIdentity.legacy(.transcript)
        guard !entry.complete.contains(identity), (entry.received[identity] ?? 0) == 0,
              entry.offer.record.lastSeq > 0,
              let descriptor = entry.offer.knownItems.first(where: { $0.kind == .transcript }),
              let mirror = await mirrorSource.completeMirroredTranscript(
                sessionID: entry.offer.record.sessionID, from: entry.sourceDeviceID,
                throughSeq: entry.offer.record.lastSeq)
        else { return }
        let destination = entry.dir.appendingPathComponent("transcript.jsonl")
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: mirror, to: destination)
            guard try TransferHash.sha256Hex(ofFileAt: destination) == descriptor.sha256 else {
                try? FileManager.default.removeItem(at: destination); return
            }
            entry.received[identity] = descriptor.chunkCount
            entry.chunkCounts[identity] = descriptor.chunkCount
            entry.itemHashes[identity] = descriptor.sha256
            entry.complete.insert(identity)
        } catch { try? FileManager.default.removeItem(at: destination) }
    }

    // MARK: Chunk

    public func receiveChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        guard let entry = staging[chunk.transferID] else {
            return [rejectChunk(chunk, .internalError, "No staged transfer.")]
        }
        let identity: TransferItemIdentity
        if chunk.kind == .backendPayload, !entry.legacyDialect,
           let itemID = chunk.itemID, Self.isSafeOpaqueItemID(itemID) {
            identity = .backendPayload(itemID)
        } else if chunk.itemID == nil,
                  chunk.kind == .bundle || chunk.kind == .transcript
                    || (entry.legacyDialect && chunk.kind == .nativeTranscript) {
            identity = .legacy(chunk.kind)
        } else {
            return [rejectChunk(chunk, .verificationFailed, "Unsupported transfer item kind.")]
        }
        guard entry.expected.contains(identity), chunk.chunkCount > 0,
              chunk.chunkIndex >= 0, chunk.chunkIndex < chunk.chunkCount,
              chunk.data.count <= TransferChunk.maxDataBytes, Self.isSHA256(chunk.sha256)
        else { return [rejectChunk(chunk, .verificationFailed, "Unexpected transfer item.")] }

        if let expected = expectedDescriptor(identity, entry: entry),
           expected.chunkCount != chunk.chunkCount || expected.sha256 != chunk.sha256 {
            return await failStaging(entry, .verificationFailed, "Transfer descriptor mismatch.")
        }
        if let count = entry.chunkCounts[identity], count != chunk.chunkCount {
            return await failStaging(entry, .verificationFailed, "Transfer chunk count changed.")
        }
        if let hash = entry.itemHashes[identity], hash != chunk.sha256 {
            return await failStaging(entry, .verificationFailed, "Transfer chunk metadata changed.")
        }
        entry.chunkCounts[identity] = chunk.chunkCount
        entry.itemHashes[identity] = chunk.sha256

        let next = entry.received[identity] ?? 0
        let ack = HostMsg.transferChunkAck(TransferChunkAck(
            transferID: chunk.transferID, kind: chunk.kind,
            chunkIndex: chunk.chunkIndex, itemID: chunk.itemID))
        if chunk.chunkIndex < next { return [ack] }
        guard chunk.chunkIndex == next else {
            return [rejectChunk(chunk, .verificationFailed, "Out-of-order chunk.")]
        }
        do {
            let handle = try openHandle(for: identity, in: entry)
            try handle.write(contentsOf: chunk.data)
            entry.received[identity] = next + 1
        } catch { return await failStaging(entry, .internalError, "Couldn't write staged chunk.") }

        if entry.received[identity] == chunk.chunkCount {
            try? entry.handles[identity]?.close(); entry.handles[identity] = nil
            let url = entry.dir.appendingPathComponent(fileName(for: identity))
            if let expected = expectedDescriptor(identity, entry: entry) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                let actualByteCount = (attributes?[.size] as? NSNumber)?.intValue ?? -1
                if actualByteCount != expected.byteCount {
                    return await failStaging(entry, .verificationFailed, "Transfer byte count mismatch.")
                }
            }
            guard (try? TransferHash.sha256Hex(ofFileAt: url)) == chunk.sha256 else {
                return await failStaging(entry, .verificationFailed, "\(chunk.kind.rawValue) hash mismatch.")
            }
            entry.complete.insert(identity)
        }

        if entry.expected.isSubset(of: entry.complete), entry.manifest == nil {
            do {
                entry.manifest = try await stage(entry)
                try await persistence.updateTransferState(
                    transferID: chunk.transferID, to: .ready, at: now())
                return [ack, .transferReady(chunk.transferID)]
            } catch {
                return [ack] + (await failStaging(entry, .internalError, "Staging failed: \(error)"))
            }
        }
        return [ack]
    }

    // MARK: Commit, cancel, recovery

    public func receiveCommit(_ transferID: String) async -> [HostMsg] {
        if let lock = try? await persistence.transfer(transferID: transferID), lock.state == .activated {
            return [.transferCommitted(transferID)]
        }
        guard let payloadDelegate, let entry = staging[transferID], let manifest = entry.manifest else {
            return [.transferReject(TransferReject(
                transferID: transferID, reason: .internalError,
                message: "Nothing staged to activate."))]
        }
        let activation = TransferDestinationActivation(
            manifest: manifest,
            status: manifest.record.lastSeq > 0 ? .awaitingInput : .idle,
            activatedAt: now())
        do {
            try await persistence.activateDestination(activation)
            await payloadDelegate.activateTransferredSession(activation)
            staging[transferID] = nil
            try? FileManager.default.removeItem(at: entry.dir)
            return [.transferCommitted(transferID)]
        } catch {
            return [.transferReject(TransferReject(
                transferID: transferID, reason: .internalError,
                message: "Activation failed: \(error)"))]
        }
    }

    public func receiveCancel(_ transferID: String) async {
        if let entry = staging[transferID] {
            for handle in entry.handles.values { try? handle.close() }
            if let manifest = entry.manifest, let payloadDelegate {
                try? await payloadDelegate.discardTransferredSession(TransferDestinationDiscard(
                    manifest: manifest, reason: .sourceCancelled, discardedAt: now()))
            }
            try? FileManager.default.removeItem(at: entry.dir)
        }
        staging[transferID] = nil
        try? await persistence.clearTransfer(transferID: transferID)
    }

    /// `excluding` names transfers a live exchange in this process still owns: recovery runs on
    /// every peer change, and a staging row it discarded mid-stream would fail the move it was
    /// never meant to touch.
    public func discardStaleInboundTransfers(excluding live: Set<String> = []) async {
        guard let active = try? await persistence.allActiveTransfers() else { return }
        for lock in active
        where lock.direction == .inbound && lock.state == .staging && !live.contains(lock.transferID) {
            let dir = stagingRoot.appendingPathComponent(lock.transferID, isDirectory: true)
            if let manifest = loadManifest(at: dir, legacyLock: lock), let payloadDelegate {
                try? await payloadDelegate.discardTransferredSession(TransferDestinationDiscard(
                    manifest: manifest, reason: .staleStaging, discardedAt: now()))
            }
            try? FileManager.default.removeItem(at: dir)
            try? await persistence.clearTransfer(transferID: lock.transferID)
        }
    }

    public func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard let active = try? await persistence.allActiveTransfers() else { return [] }
        var result: [TransferRecoverableInboundTransfer] = []
        for lock in active where lock.direction == .inbound && lock.state == .ready {
            let dir = stagingRoot.appendingPathComponent(lock.transferID, isDirectory: true)
            guard let manifest = staging[lock.transferID]?.manifest
                    ?? loadManifest(at: dir, legacyLock: lock) else {
                try? FileManager.default.removeItem(at: dir)
                try? await persistence.clearTransfer(transferID: lock.transferID)
                continue
            }
            result.append(TransferRecoverableInboundTransfer(manifest: manifest))
        }
        return result.sorted {
            ($0.stagedAt, $0.transferID) < ($1.stagedAt, $1.transferID)
        }
    }

    @discardableResult
    public func activateRecoveredTransfer(
        _ transferID: String
    ) async throws -> TransferDestinationActivation? {
        guard let payloadDelegate else {
            throw SessionTransferError.unavailable("Session transfer is unavailable on this device.")
        }
        let dir = stagingRoot.appendingPathComponent(transferID, isDirectory: true)
        let legacyLock = try? await persistence.transfer(transferID: transferID)
        guard let manifest = staging[transferID]?.manifest
                ?? loadManifest(at: dir, legacyLock: legacyLock) else { return nil }
        // A hand-activated arrival never continues a paused turn: its source may have restored
        // the session and resumed it (B2).
        let activation = TransferDestinationActivation(
            manifest: manifest,
            status: manifest.record.lastSeq > 0 ? .awaitingInput : .idle,
            activatedAt: now(), origin: .recovery)
        try await persistence.activateDestination(activation)
        await payloadDelegate.activateTransferredSession(activation)
        staging[transferID] = nil
        try? FileManager.default.removeItem(at: dir)
        return activation
    }

    public func discardRecoveredTransfer(_ transferID: String) async throws {
        let dir = stagingRoot.appendingPathComponent(transferID, isDirectory: true)
        let legacyLock = try? await persistence.transfer(transferID: transferID)
        guard let manifest = staging[transferID]?.manifest
                ?? loadManifest(at: dir, legacyLock: legacyLock) else {
            staging[transferID] = nil
            try? FileManager.default.removeItem(at: dir)
            try await persistence.clearTransfer(transferID: transferID)
            return
        }
        if let payloadDelegate {
            try await payloadDelegate.discardTransferredSession(TransferDestinationDiscard(
                manifest: manifest, reason: .userDiscardedRecovery, discardedAt: now()))
        }
        staging[transferID] = nil
        try? FileManager.default.removeItem(at: dir)
        try await persistence.clearTransfer(transferID: transferID)
    }

    public func clearInboundStaging(_ transferID: String) async {
        try? await discardRecoveredTransfer(transferID)
    }

    // MARK: Staging

    private func stage(_ entry: Staging) async throws -> TransferStagedSessionManifest {
        let record = entry.offer.record
        let bundleURL = entry.dir.appendingPathComponent("session.bundle")
        let slug = String(record.branch.dropFirst("nucleic/".count))
        let worktreeURL = entry.project.worktreeBase.appendingPathComponent(slug, isDirectory: true)
        let worktree = try await repository.stageWorktree(TransferStageWorktreeRequest(
            transferID: entry.offer.transferID, sessionID: record.sessionID,
            projectRoot: entry.project.root, bundleURL: bundleURL, branch: record.branch,
            baseSHA: record.baseSHA, destinationURL: worktreeURL))
        do {
            let transcriptDir = entry.project.transcriptsRoot
                .appendingPathComponent(record.sessionID.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
            let transcriptURL = transcriptDir.appendingPathComponent("transcript.jsonl")
            try? FileManager.default.removeItem(at: transcriptURL)
            try FileManager.default.copyItem(
                at: entry.dir.appendingPathComponent("transcript.jsonl"), to: transcriptURL)

            var stagedPayloads: [TransferStagedPayload] = []
            var restoresBackendSession = false
            var nativeTranscriptPath: String?
            for plan in entry.payloadPlans.values.sorted(by: { $0.descriptor.itemID < $1.descriptor.itemID }) {
                var placed = false
                if plan.disposition == .receive, entry.complete.contains(plan.wireIdentity),
                   let destination = plan.destinationURL {
                    do {
                        try FileManager.default.createDirectory(
                            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.copyItem(
                            at: entry.dir.appendingPathComponent(fileName(for: plan.wireIdentity)),
                            to: destination)
                        placed = true
                        if plan.descriptor.itemID == TransferBackendPayloadSource.claudeNativeTranscriptItemID
                            || (entry.legacyDialect && plan.descriptor.itemID == "nativeTranscript") {
                            nativeTranscriptPath = destination.path
                        }
                    } catch { placed = false }
                }
                restoresBackendSession = restoresBackendSession
                    || (placed && plan.descriptor.restoresBackendSession)
                stagedPayloads.append(TransferStagedPayload(
                    descriptor: plan.descriptor, destinationURL: plan.destinationURL,
                    disposition: plan.disposition, verified: placed))
            }
            let effectiveBackendSessionID = restoresBackendSession ? record.backendSessionID : nil

            let sourceHeader = try TransferTranscriptHeader.read(from: transcriptURL)
            let destinationHeader = sourceHeader.replacingDestination(
                worktree: worktree.path.path,
                nativeTranscriptPath: nativeTranscriptPath,
                backendSessionID: effectiveBackendSessionID)
            try destinationHeader.rewriteFile(at: transcriptURL)

            let manifest = TransferStagedSessionManifest(
                transferID: entry.offer.transferID, sourceDeviceID: entry.sourceDeviceID,
                record: record, project: entry.project, worktree: worktree,
                transcriptURL: transcriptURL, payloads: stagedPayloads,
                effectiveBackendSessionID: effectiveBackendSessionID,
                nativeTranscriptPath: nativeTranscriptPath,
                revertEpoch: sourceHeader.revertEpoch ?? 0, stagedAt: now(),
                evacuation: entry.offer.evacuation, stepCheckpoint: entry.offer.stepCheckpoint)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(
                to: entry.dir.appendingPathComponent(Self.stagedManifestName), options: .atomic)
            return manifest
        } catch {
            try? await repository.discardWorktree(TransferDiscardWorktreeRequest(
                transferID: entry.offer.transferID, sessionID: record.sessionID,
                projectRoot: entry.project.root, worktree: worktree))
            try? FileManager.default.removeItem(
                at: entry.project.transcriptsRoot
                    .appendingPathComponent(record.sessionID.rawValue, isDirectory: true))
            for plan in entry.payloadPlans.values {
                if let destinationURL = plan.destinationURL { try? FileManager.default.removeItem(at: destinationURL) }
            }
            throw error
        }
    }

    // MARK: Helpers

    private func expectedDescriptor(
        _ identity: TransferItemIdentity, entry: Staging
    ) -> (byteCount: Int, chunkCount: Int, sha256: String)? {
        switch identity {
        case .legacy(.bundle): return nil
        case .legacy(let kind):
            guard let descriptor = entry.offer.knownItems.first(where: { $0.kind == kind }) else { return nil }
            return (descriptor.byteCount, descriptor.chunkCount, descriptor.sha256)
        case .backendPayload(let itemID):
            guard let descriptor = entry.payloadPlans[itemID]?.descriptor else { return nil }
            return (descriptor.byteCount, descriptor.chunkCount, descriptor.sha256)
        }
    }

    private func openHandle(
        for identity: TransferItemIdentity, in entry: Staging
    ) throws -> FileHandle {
        if let handle = entry.handles[identity] { return handle }
        let url = entry.dir.appendingPathComponent(fileName(for: identity))
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        entry.handles[identity] = handle
        return handle
    }

    private func fileName(for identity: TransferItemIdentity) -> String {
        switch identity {
        case .legacy(.bundle): "session.bundle"
        case .legacy(.transcript): "transcript.jsonl"
        case .legacy(.nativeTranscript): "native.jsonl"
        case .legacy(let kind): "unsupported-\(kind.rawValue)"
        case .backendPayload(let itemID): "backend-\(itemID).payload"
        }
    }

    private func rejectChunk(
        _ chunk: TransferChunk, _ reason: TransferRejectReason, _ message: String
    ) -> HostMsg {
        .transferReject(TransferReject(transferID: chunk.transferID, reason: reason, message: message))
    }

    private func failStaging(
        _ entry: Staging, _ reason: TransferRejectReason, _ message: String
    ) async -> [HostMsg] {
        for handle in entry.handles.values { try? handle.close() }
        if let manifest = entry.manifest, let payloadDelegate {
            try? await payloadDelegate.discardTransferredSession(TransferDestinationDiscard(
                manifest: manifest, reason: .verificationFailed, discardedAt: now()))
        }
        try? FileManager.default.removeItem(at: entry.dir)
        staging[entry.offer.transferID] = nil
        try? await persistence.clearTransfer(transferID: entry.offer.transferID)
        return [.transferReject(TransferReject(
            transferID: entry.offer.transferID, reason: reason, message: message))]
    }

    private struct LegacyStagedSession: Decodable {
        let id: SessionID
        let projectID: ProjectID
        let backend: BackendID
        let backendSessionID: String?
        let title: String
        let worktreePath: String?
        let branch: String?
        let baseSHA: String?
        let model: String?
        let effort: String?
        let lastSeq: UInt64
        let revertEpoch: UInt64?
        let transcriptPath: String
        let nativeTranscriptPath: String?
        let hydrangeaOriginDeviceID: String?
        let createdAt: Date
        let updatedAt: Date?
    }

    private func loadManifest(
        at directory: URL, legacyLock: SessionTransferLock?
    ) -> TransferStagedSessionManifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.stagedManifestName))
        else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        if let manifest = try? decoder.decode(TransferStagedSessionManifest.self, from: data) {
            return manifest
        }

        // Stage R replaced the old JSON-encoded `Session` recovery file with a DTO manifest. Keep
        // stranded `.ready` arrivals written by the immediately preceding release recoverable,
        // without reintroducing the app's `Session` type into the importer boundary.
        guard let legacyLock,
              let legacy = try? JSONDecoder().decode(LegacyStagedSession.self, from: data),
              let worktreePath = legacy.worktreePath,
              let branch = legacy.branch, let baseSHA = legacy.baseSHA else { return nil }
        let worktreeURL = URL(fileURLWithPath: worktreePath)
        let transcriptURL = URL(fileURLWithPath: legacy.transcriptPath)
        return TransferStagedSessionManifest(
            manifestVersion: 0, transferID: legacyLock.transferID,
            sourceDeviceID: legacyLock.peerDeviceID,
            record: SessionTransferRecord(
                sessionID: legacy.id, backend: legacy.backend,
                backendSessionID: legacy.backendSessionID, title: legacy.title,
                branch: branch, baseSHA: baseSHA, model: legacy.model, effort: legacy.effort,
                lastSeq: legacy.lastSeq, createdAt: legacy.createdAt,
                hydrangeaOriginDeviceID: legacy.hydrangeaOriginDeviceID),
            project: TransferDestinationProject(
                projectID: legacy.projectID,
                root: worktreeURL.deletingLastPathComponent(), defaultBranch: "main",
                worktreeBase: worktreeURL.deletingLastPathComponent(),
                transcriptsRoot: transcriptURL.deletingLastPathComponent()
                    .deletingLastPathComponent()),
            worktree: TransferStagedWorktree(path: worktreeURL, branch: branch, baseSHA: baseSHA),
            transcriptURL: transcriptURL, payloads: [],
            effectiveBackendSessionID: legacy.backendSessionID,
            nativeTranscriptPath: legacy.nativeTranscriptPath,
            revertEpoch: legacy.revertEpoch ?? 0,
            stagedAt: legacy.updatedAt ?? legacy.createdAt)
    }

    private func validateDescriptors(_ descriptors: [TransferBackendPayloadDescriptor]) -> Bool {
        guard descriptors.count <= 64 else { return false }
        var itemIDs: Set<String> = []
        for descriptor in descriptors {
            guard Self.isSafeOpaqueItemID(descriptor.itemID), itemIDs.insert(descriptor.itemID).inserted,
                  descriptor.payloadVersion > 0, descriptor.metadata.count <= 64 * 1024,
                  descriptor.byteCount >= 0, descriptor.chunkCount > 0,
                  Self.isSHA256(descriptor.sha256)
            else { return false }
        }
        return true
    }

    static func isSafeOpaqueItemID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128, value.utf8.allSatisfy({ $0 < 128 }) else {
            return false
        }
        return isSafePathComponent(value)
    }

    public static func isSafePathComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255, value != ".", value != ".." else { return false }
        if value.hasPrefix(".") || value.hasPrefix("-") { return false }
        if value.contains("/") || value.contains("\\") || value.contains("\0") || value.contains("..") {
            return false
        }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func isSafeBranch(_ branch: String) -> Bool {
        guard branch.hasPrefix("nucleic/") else { return false }
        return isSafePathComponent(String(branch.dropFirst("nucleic/".count)))
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    static let stagedManifestName = "staged-session.json"
}
