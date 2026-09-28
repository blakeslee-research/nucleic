import Foundation

@testable import HydrangeaCore
import HydrangeaProtocol

enum HydrangeaStorageModeLoopbackError: Error {
    case duplicateMember(String)
    case missingMember(String)
    case missingOwner(UUID)
    case missingHead(UUID)
    case unexpectedEvictionPreparation(String)
}

final class LoopbackMember: @unchecked Sendable {
    fileprivate final class Settings: @unchecked Sendable {
        private let lock = NSLock()
        private var roleValue: HydrangeaStorageRole
        private var capBytesValue: UInt64?
        private var acceptsValue: Bool
        private var remainingBytesValue: UInt64?

        init(
            role: HydrangeaStorageRole, capBytes: UInt64?, accepts: Bool,
            remainingBytes: UInt64?
        ) {
            self.roleValue = role
            self.capBytesValue = capBytes
            self.acceptsValue = accepts
            self.remainingBytesValue = remainingBytes
        }

        var role: HydrangeaStorageRole { lock.withLock { roleValue } }
        var capBytes: UInt64? { lock.withLock { capBytesValue } }
        var accepts: Bool { lock.withLock { acceptsValue } }
        var remainingBytes: UInt64? { lock.withLock { remainingBytesValue } }

        func setCapBytes(_ value: UInt64?) {
            lock.withLock { capBytesValue = value }
        }

        func setRole(_ value: HydrangeaStorageRole) {
            lock.withLock { roleValue = value }
        }

        func setAdvertisement(accepts: Bool, remainingBytes: UInt64?) {
            lock.withLock {
                acceptsValue = accepts
                remainingBytesValue = remainingBytes
            }
        }
    }

    let deviceID: String
    var role: HydrangeaStorageRole { settings.role }
    let root: URL
    let store: HydrangeaShardStore
    let policy: HydrangeaStoragePolicy
    let coordinator: HydrangeaSyncCoordinator
    fileprivate let settings: Settings

    fileprivate init(
        deviceID: String, root: URL, store: HydrangeaShardStore,
        policy: HydrangeaStoragePolicy, coordinator: HydrangeaSyncCoordinator,
        settings: Settings
    ) {
        self.deviceID = deviceID
        self.root = root
        self.store = store
        self.policy = policy
        self.coordinator = coordinator
        self.settings = settings
    }

    func setCapBytes(_ value: UInt64?) {
        settings.setCapBytes(value)
    }

    /// Changes the storage mode the member advertises and admits under. Takes effect on the
    /// next `refreshRosters`, as a real settings change does on the next placement roster.
    func setRole(_ value: HydrangeaStorageRole) {
        settings.setRole(value)
    }

    func projectDirectoryExists(_ projectUUID: UUID) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: root.appendingPathComponent(projectUUID.uuidString).path,
            isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

final class LoopbackMesh: @unchecked Sendable {
    struct Produced: Sendable {
        let head: HydrangeaHead
        let manifestID: String
        let shardIDs: [String]
    }

    static let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)
    static let largeCap: UInt64 = 8 * 1024 * 1024 * 1024
    static let largeRemaining: UInt64 = 8 * 1024 * 1024 * 1024

    let root: URL
    let key: HydrangeaCrypto.ProjectKey

    private let lock = NSLock()
    private var membersByID: [String: LoopbackMember] = [:]
    private var partitioned: Set<String> = []
    private var linkClasses: [String: HydrangeaSyncCoordinator.TransportClass] = [:]
    private var ownerByProject: [UUID: String] = [:]
    private var nowValue: Date

    init(now: Date = LoopbackMesh.fixedNow) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-storage-loopback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        key = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
        nowValue = now
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func setNow(_ now: Date) {
        lock.withLock { nowValue = now }
    }

    func now() -> Date {
        lock.withLock { nowValue }
    }

    @discardableResult
    func addMember(
        _ deviceID: String, role: HydrangeaStorageRole,
        capBytes: UInt64? = LoopbackMesh.largeCap,
        accepts: Bool = true,
        remainingBytes: UInt64? = LoopbackMesh.largeRemaining,
        relayPayloadLimit: UInt64 = HydrangeaSyncCoordinator.defaultRelayPayloadLimit
    ) throws -> LoopbackMember {
        guard lock.withLock({ membersByID[deviceID] == nil }) else {
            throw HydrangeaStorageModeLoopbackError.duplicateMember(deviceID)
        }
        let memberRoot = root.appendingPathComponent(deviceID, isDirectory: true)
        try FileManager.default.createDirectory(
            at: memberRoot, withIntermediateDirectories: true)
        let heldKey = key
        let store = HydrangeaShardStore(root: memberRoot, keyProvider: { _ in heldKey })
        let policy = HydrangeaStoragePolicy(selfDeviceID: deviceID)
        let settings = LoopbackMember.Settings(
            role: role, capBytes: capBytes, accepts: accepts,
            remainingBytes: remainingBytes)
        let transport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak self] peer, projectUUID in
                guard let self else { return nil }
                return await self.fetchHeads(
                    from: deviceID, peer: peer, projectUUID: projectUUID)
            },
            fetchManifests: { [weak self] peer, projectUUID, ids in
                guard let self, self.canRoute(from: deviceID, to: peer),
                      let source = self.member(peer)
                else { return [:] }
                var result: [String: Data] = [:]
                for id in ids {
                    if let blob = await source.store.manifestBlob(
                        id: id, projectUUID: projectUUID)
                    {
                        result[id] = blob
                    }
                }
                return result
            },
            fetchShards: { [weak self] peer, projectUUID, ids in
                guard let self, self.canRoute(from: deviceID, to: peer),
                      let source = self.member(peer)
                else { return [:] }
                var result: [String: Data] = [:]
                for id in ids {
                    if let blob = await source.store.shard(
                        id: id, projectUUID: projectUUID)
                    {
                        result[id] = blob
                    }
                }
                return result
            },
            transportClass: { [weak self] peer in
                self?.transportClass(from: deviceID, to: peer) ?? .unknown
            })
        let coordinator = HydrangeaSyncCoordinator(
            store: store,
            keyProvider: { _ in heldKey },
            transport: transport,
            relayPayloadLimit: relayPayloadLimit,
            holdDecision: { projectUUID, ownerDeviceID in
                await policy.noteVerifiedOwner(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
                return await policy.holdDecision(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
            },
            capacityAdmission: { plan in
                do {
                    let usage = try await store.strictTotalUsage()
                    let counted = await Self.bytesCountedAgainstCap(
                        usage: usage, store: store)
                    switch await store.reserve(
                        bytes: plan.additionalBytes,
                        capBytes: settings.capBytes,
                        countedBytes: counted)
                    {
                    case .admitted(let reservation):
                        return .admitted(reservation)
                    case .deferredDiskCap(let requiredBytes, let availableBytes):
                        return .deferredDiskCap(
                            requiredBytes: requiredBytes,
                            availableBytes: availableBytes)
                    }
                } catch {
                    if settings.role == .all { return .admitted(nil) }
                    return .deferredDiskCap(
                        requiredBytes: plan.additionalBytes, availableBytes: 0)
                }
            },
            ledgerWriter: { [weak self] projectUUID, decision, _ in
                let timestamp = self?.now() ?? LoopbackMesh.fixedNow
                await Self.writeLedger(
                    store: store, projectUUID: projectUUID,
                    decision: decision, now: timestamp, acceptedHead: true)
            })
        let member = LoopbackMember(
            deviceID: deviceID, root: memberRoot, store: store,
            policy: policy, coordinator: coordinator, settings: settings)
        lock.withLock { membersByID[deviceID] = member }
        return member
    }

    func member(_ deviceID: String) -> LoopbackMember? {
        lock.withLock { membersByID[deviceID] }
    }

    func members() -> [LoopbackMember] {
        lock.withLock {
            membersByID.values.sorted { $0.deviceID < $1.deviceID }
        }
    }

    func advertise(
        _ member: LoopbackMember, accepts: Bool, remainingBytes: UInt64?
    ) {
        member.settings.setAdvertisement(
            accepts: accepts, remainingBytes: remainingBytes)
    }

    func refreshRosters(memberOrder: [String]? = nil) async {
        let allMembers = members()
        let byID = Dictionary(uniqueKeysWithValues: allMembers.map { ($0.deviceID, $0) })
        let ordered = (memberOrder ?? allMembers.map(\.deviceID)).compactMap { byID[$0] }
        let advertisements = ordered.map(Self.advertisement)
        let snapshot = HydrangeaPlacementRosterSnapshot(members: advertisements)
        for member in allMembers {
            await member.policy.replaceRoster(
                snapshot,
                selfAdvertisement: Self.advertisement(member))
        }
        for member in allMembers {
            await reconcileHoldingLedgers(member, now: now())
        }
    }

    @discardableResult
    func produce(
        owner: LoopbackMember, project: UUID, sessionID: String, bytes: Int
    ) async throws -> Produced {
        let crypto = HydrangeaCrypto(projectKey: key)
        let streamKey = HydrangeaStreamKey(
            projectUUID: project, stream: .worktreeSnapshot, sessionID: sessionID)
        let existing = await owner.store.heads(projectUUID: project)[streamKey]
        let sequence = (existing?.snapshotSeq ?? 0) + 1
        let refs = try await HydrangeaPayload.shard(
            Data(repeating: UInt8(truncatingIfNeeded: sequence), count: bytes),
            projectUUID: project, crypto: crypto, store: owner.store)
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .worktreeSnapshot,
            sessionID: sessionID, ownerDeviceID: owner.deviceID,
            ownerGeneration: 1, snapshotSeq: sequence,
            parentManifest: existing?.manifestID, payloadKind: .gitPack,
            shards: refs, createdAtMs: sequence)
        let sealed = try manifest.sealed(with: crypto)
        try await owner.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: project)
        let head = manifest.head(manifestID: sealed.id)
        try await owner.store.advanceHead(head)
        await owner.policy.noteVerifiedOwner(
            projectUUID: project, ownerDeviceID: owner.deviceID)
        await Self.writeLedger(
            store: owner.store, projectUUID: project, decision: .owner,
            now: now(), acceptedHead: true)
        lock.withLock { ownerByProject[project] = owner.deviceID }
        return Produced(
            head: head, manifestID: sealed.id, shardIDs: refs.map(\.id))
    }

    func gossip(project: UUID) async throws {
        guard let ownerID = lock.withLock({ ownerByProject[project] }),
              let owner = member(ownerID)
        else { throw HydrangeaStorageModeLoopbackError.missingOwner(project) }
        let heads = await owner.store.heads(projectUUID: project).values.sorted {
            $0.manifestID < $1.manifestID
        }
        guard !heads.isEmpty else {
            throw HydrangeaStorageModeLoopbackError.missingHead(project)
        }
        let allMembers = members()
        for receiver in allMembers where receiver.deviceID != ownerID {
            guard canRoute(from: receiver.deviceID, to: ownerID) else { continue }
            let fallbackPeers = connectedPeers(for: receiver).subtracting([ownerID]).sorted()
            for head in heads {
                await receiver.coordinator.observeHeadAdvanced(
                    head, from: ownerID, candidates: fallbackPeers)
            }
        }
        for receiver in allMembers {
            await receiver.coordinator.reconcile(
                projectUUID: project,
                peers: connectedPeers(for: receiver).sorted())
        }
    }

    func partition(_ member: LoopbackMember) async {
        lock.withLock { _ = partitioned.insert(member.deviceID) }
        for other in members() where other.deviceID != member.deviceID {
            await other.coordinator.markPeerDisconnected(member.deviceID)
            await member.coordinator.markPeerDisconnected(other.deviceID)
        }
    }

    func rejoin(_ member: LoopbackMember) async {
        lock.withLock { _ = partitioned.remove(member.deviceID) }
        for other in members() where other.deviceID != member.deviceID {
            await other.coordinator.markPeerConnected(member.deviceID)
            await member.coordinator.markPeerConnected(other.deviceID)
        }
    }

    func setTransportClass(
        from requester: LoopbackMember, to peer: LoopbackMember,
        _ transportClass: HydrangeaSyncCoordinator.TransportClass
    ) {
        lock.withLock {
            linkClasses[Self.linkKey(from: requester.deviceID, to: peer.deviceID)] =
                transportClass
        }
    }

    func fetchHeads(
        from requester: String, peer: String, projectUUID: UUID?
    ) async -> [HydrangeaHead]? {
        guard canRoute(from: requester, to: peer), let source = member(peer) else {
            return nil
        }
        if let projectUUID {
            return Array(await source.store.writerHeads(projectUUID: projectUUID).values)
        }
        var result: [HydrangeaHead] = []
        for project in await source.store.knownProjects() {
            result += await source.store.writerHeads(projectUUID: project).values
        }
        return result
    }

    func runEvictionPass(
        _ member: LoopbackMember,
        inventory: HydrangeaStorageInventorySnapshot?, now: Date
    ) async -> HydrangeaEvictionPassReport {
        let projects: [UUID]
        do {
            projects = try await member.store.strictKnownProjects()
        } catch {
            return HydrangeaEvictionPassReport(errors: [
                .init(projectUUID: nil, message: String(describing: error))
            ])
        }
        guard member.role == .optimize else { return HydrangeaEvictionPassReport() }

        var kept: [HydrangeaEvictionPassReport.Kept] = []
        var errors: [HydrangeaEvictionPassReport.Failure] = []
        for project in projects {
            let decision = await member.policy.holdDecision(projectUUID: project)
            let ledgerState = await member.store.holdingLedger(project: project)
            if case .present(let ledger) = ledgerState {
                let reason = Self.holdingReason(for: decision)
                try? await member.store.writeHoldingLedger(
                    ledger.transitioned(to: reason, now: now))
            }

            let heads: [HydrangeaStoredHeadKey: HydrangeaHead]
            let digest: String
            var replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>] = [:]
            do {
                heads = try await member.store.strictWriterHeads(projectUUID: project)
                digest = try await member.store.writerHeadsDigest(of: heads)
                for (storedKey, head) in heads {
                    guard let manifest = try await member.store.manifest(
                        id: head.manifestID, projectUUID: project),
                          manifest.project.uuid == project,
                          manifest.stream == head.key.stream,
                          manifest.sessionID == head.key.sessionID,
                          manifest.ownerGeneration == head.ownerGeneration,
                          manifest.snapshotSeq == head.snapshotSeq,
                          (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1),
                          !HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey)
                            || storedKey.writerDeviceID == manifest.ownerDeviceID
                    else { throw HydrangeaStorageModeLoopbackError.missingHead(project) }
                    await member.policy.noteVerifiedOwner(
                        projectUUID: project, ownerDeviceID: manifest.ownerDeviceID)
                    replicaSetsByLane[storedKey] = await member.policy.replicaSet(
                        projectUUID: project, ownerDeviceID: manifest.ownerDeviceID) ?? []
                }
            } catch {
                errors.append(.init(projectUUID: project, message: String(describing: error)))
                kept.append(.init(projectUUID: project, reason: .headsUnreadable))
                continue
            }

            let budget: HydrangeaStorageBudgetSnapshot?
            do {
                let usage = try await member.store.strictTotalUsage()
                let counted = await Self.bytesCountedAgainstCap(
                    usage: usage, store: member.store)
                budget = HydrangeaStorageBudget.evaluate(
                    role: member.role, capBytes: member.settings.capBytes,
                    bytesUsedTotal: usage.bytesTotal,
                    bytesCountedAgainstCap: counted,
                    volumeFreeBytes: member.settings.remainingBytes,
                    previouslyAccepting: member.settings.accepts)
            } catch {
                budget = nil
            }
            let owners = await member.policy.knownOwners(projectUUID: project)
            let connected = connectedPeers(for: member)
            let verdict = HydrangeaEvictionPlanner.evaluate(.init(
                projectUUID: project, decision: decision,
                ledgerState: ledgerState, headsDigest: digest,
                headCount: heads.count,
                knownOwners: owners, connectedPeers: connected,
                inventory: inventory, overCap: budget?.overCap == true,
                diskPressure: budget.map {
                    $0.effectiveRemainingBytes < HydrangeaStorageBudget.lowWaterBytes
                } ?? false,
                selfDeviceID: member.deviceID, now: now,
                replicaSetsByLane: replicaSetsByLane))
            guard case .candidate(let laneRequirements, _) = verdict else {
                if case .keep(let reason) = verdict {
                    kept.append(.init(projectUUID: project, reason: reason))
                }
                continue
            }
            // Union only to address one round-trip; every reply is still counted per lane below.
            let candidates = laneRequirements.values.reduce(into: Set<String>()) {
                $0.formUnion($1.confirmationCandidates)
            }

            let confirmed = await member.coordinator.confirmedHoldersByLane(
                projectUUID: project, heads: heads, among: candidates)
            guard heads.keys.allSatisfy({ storedKey in
                guard let requirement = laneRequirements[storedKey], requirement.required > 0
                else { return false }
                return confirmed[storedKey, default: []].count >= requirement.required
            }) else {
                kept.append(.init(projectUUID: project, reason: .confirmationInsufficient))
                continue
            }
            let stillConnected = confirmed.values.reduce(into: Set<String>()) {
                $0.formUnion($1)
            }.intersection(connectedPeers(for: member))
            let stillConfirmed = await member.coordinator.confirmedHoldersByLane(
                projectUUID: project, heads: heads,
                among: stillConnected)
            guard heads.keys.allSatisfy({ storedKey in
                guard let requirement = laneRequirements[storedKey], requirement.required > 0
                else { return false }
                return stillConfirmed[storedKey, default: []].count >= requirement.required
            }) else {
                kept.append(.init(projectUUID: project, reason: .confirmationDisconnected))
                continue
            }

            switch await member.store.prepareEviction(
                project: project, expectedHeadsDigest: digest)
            {
            case .prepared(let preparation):
                do {
                    let result = try await member.store.commitEviction(preparation)
                    return HydrangeaEvictionPassReport(
                        inspected: projects, kept: kept,
                        evicted: .init(
                            projectUUID: result.projectUUID,
                            bytesFreed: result.bytesFreed),
                        errors: errors)
                } catch {
                    try? await member.store.cancelEviction(preparation)
                    errors.append(.init(
                        projectUUID: project, message: String(describing: error)))
                }
            case .busy:
                kept.append(.init(projectUUID: project, reason: .projectBusy))
            case .missing:
                kept.append(.init(projectUUID: project, reason: .projectMissing))
            case .changed:
                kept.append(.init(projectUUID: project, reason: .headsChanged))
            case .unreadable(let message):
                _ = try? await member.store.recoverPendingEvictions()
                errors.append(.init(projectUUID: project, message: message))
                kept.append(.init(projectUUID: project, reason: .headsUnreadable))
            }
        }
        return HydrangeaEvictionPassReport(
            inspected: projects, kept: kept, errors: errors)
    }

    func connectedPeers(for member: LoopbackMember) -> Set<String> {
        let snapshot = lock.withLock { (Set(membersByID.keys), partitioned) }
        guard !snapshot.1.contains(member.deviceID) else { return [] }
        return snapshot.0.subtracting([member.deviceID]).subtracting(snapshot.1)
    }

    private func canRoute(from requester: String, to peer: String) -> Bool {
        lock.withLock {
            membersByID[requester] != nil && membersByID[peer] != nil
                && !partitioned.contains(requester) && !partitioned.contains(peer)
        }
    }

    private func transportClass(
        from requester: String, to peer: String
    ) -> HydrangeaSyncCoordinator.TransportClass {
        lock.withLock {
            guard membersByID[requester] != nil, membersByID[peer] != nil,
                  !partitioned.contains(requester), !partitioned.contains(peer)
            else { return .unknown }
            return linkClasses[Self.linkKey(from: requester, to: peer)] ?? .direct
        }
    }

    private func reconcileHoldingLedgers(_ member: LoopbackMember, now: Date) async {
        for project in await member.store.knownProjects() {
            let decision = await member.policy.holdDecision(projectUUID: project)
            switch await member.store.holdingLedger(project: project) {
            case .present(let ledger):
                try? await member.store.writeHoldingLedger(
                    ledger.transitioned(to: Self.holdingReason(for: decision), now: now))
            case .absent:
                let reason = Self.holdingReason(for: decision)
                let unassignedSince = reason == .unassigned ? now : nil
                try? await member.store.writeHoldingLedger(HydrangeaHoldingLedger(
                    projectUUID: project, holdingReason: reason,
                    unassignedSince: unassignedSince, updatedAt: now))
            case .unreadable:
                break
            }
        }
    }

    private static func advertisement(
        _ member: LoopbackMember
    ) -> HydrangeaPlacementPeerAdvertisement {
        HydrangeaPlacementPeerAdvertisement(
            deviceID: member.deviceID, canMirrorHydrangea: true,
            allCopies: member.role == .all,
            alwaysOn: false,
            acceptsNewPlacements: member.settings.accepts,
            advertisedRemainingBytes: member.settings.remainingBytes)
    }

    private static func bytesCountedAgainstCap(
        usage: HydrangeaStoreTotalUsage, store: HydrangeaShardStore
    ) async -> UInt64 {
        var counted: UInt64 = 0
        for (project, bytes) in usage.bytesByProject {
            if case .present(let ledger) = await store.holdingLedger(project: project),
               ledger.holdingReason == .owner
            {
                continue
            }
            let sum = counted.addingReportingOverflow(bytes)
            counted = sum.overflow ? .max : sum.partialValue
        }
        return counted
    }

    private static func writeLedger(
        store: HydrangeaShardStore, projectUUID: UUID,
        decision: HydrangeaHoldDecision, now: Date, acceptedHead: Bool
    ) async {
        let reason = holdingReason(for: decision)
        let ledger: HydrangeaHoldingLedger
        switch await store.holdingLedger(project: projectUUID) {
        case .present(let current):
            let transitioned = current.transitioned(to: reason, now: now)
            ledger = HydrangeaHoldingLedger(
                projectUUID: transitioned.projectUUID,
                holdingReason: transitioned.holdingReason,
                previousAssignedReason: transitioned.previousAssignedReason,
                unassignedSince: transitioned.unassignedSince,
                lastAcceptedHeadAt: acceptedHead ? now : transitioned.lastAcceptedHeadAt,
                updatedAt: now)
        case .absent, .unreadable:
            ledger = HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: reason,
                unassignedSince: reason == .unassigned ? now : nil,
                lastAcceptedHeadAt: acceptedHead ? now : nil, updatedAt: now)
        }
        try? await store.writeHoldingLedger(ledger)
    }

    private static func holdingReason(
        for decision: HydrangeaHoldDecision
    ) -> HydrangeaHoldingReason {
        switch decision {
        case .owner: .owner
        case .pinned: .pinned
        case .replica: .replica
        case .notAssigned: .unassigned
        case .unknown: .unknown
        }
    }

    private static func linkKey(from requester: String, to peer: String) -> String {
        "\(requester)\u{0}\(peer)"
    }
}
