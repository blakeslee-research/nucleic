import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@Suite("Hydrangea eviction planner")
struct HydrangeaEvictionPlannerTests {
    private let projectUUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func lane(
        _ writer: String?, stream: HydrangeaStreamKind = .history
    ) -> HydrangeaStoredHeadKey {
        HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: nil),
            writerDeviceID: writer)
    }

    private func inventory(
        complete: Bool = true,
        open: Bool = false,
        lastActiveAt: Date? = Date(timeIntervalSince1970: 1_900_000_000),
        empty: Bool = false
    ) -> HydrangeaStorageInventorySnapshot {
        HydrangeaStorageInventorySnapshot(
            capturedAt: now,
            isComplete: complete,
            ownedProjectUUIDs: empty ? [] : [projectUUID],
            openProjectUUIDs: open ? [projectUUID] : [],
            sessions: empty ? [] : [.init(
                sessionID: "session",
                projectUUID: projectUUID,
                isOpen: open,
                lastActiveAt: lastActiveAt)])
    }

    private func ledger(unassignedAt: Date? = nil) -> HydrangeaHoldingLedgerState {
        .present(HydrangeaHoldingLedger(
            projectUUID: projectUUID,
            holdingReason: .unassigned,
            unassignedSince: unassignedAt
                ?? now.addingTimeInterval(-HydrangeaEvictionPlanner.graceInterval),
            updatedAt: now))
    }

    private func evaluate(
        decision: HydrangeaHoldDecision = .notAssigned,
        ledgerState: HydrangeaHoldingLedgerState? = nil,
        headsDigest: String? = "digest",
        headCount: Int = 1,
        /// Test-local shorthand for "one lane, this placement set". The planner itself no longer
        /// accepts an aggregate replica set — only `replicaSetsByLane` decides.
        replicaSet: Set<String>? = ["peer-a", "peer-b"],
        knownOwners: Set<String> = ["owner", "self"],
        connectedPeers: Set<String> = ["peer-a", "peer-b", "owner", "self"],
        inventory: HydrangeaStorageInventorySnapshot?? = nil,
        overCap: Bool = false,
        diskPressure: Bool = false,
        replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]?? = nil
    ) -> HydrangeaEvictionVerdict {
        HydrangeaEvictionPlanner.evaluate(.init(
            projectUUID: projectUUID,
            decision: decision,
            ledgerState: ledgerState ?? ledger(),
            headsDigest: headsDigest,
            headCount: headCount,
            knownOwners: knownOwners,
            connectedPeers: connectedPeers,
            inventory: inventory ?? self.inventory(),
            overCap: overCap,
            diskPressure: diskPressure,
            selfDeviceID: "self",
            now: now,
            replicaSetsByLane: replicaSetsByLane
                ?? replicaSet.map { [lane("owner"): $0] }))
    }

    @Test("Open projects are protected")
    func protectedOpen() {
        #expect(evaluate(inventory: inventory(open: true)) == .keep(.protectedOpen))
    }

    @Test("Cap pressure skips grace but not the other gates")
    func capPressure() {
        guard case .candidate(_, let reason) = evaluate(
            ledgerState: ledger(unassignedAt: now), overCap: true)
        else {
            Issue.record("expected pressure candidate")
            return
        }
        #expect(reason == .capPressure)
        #expect(evaluate(
            ledgerState: .unreadable("bad"), overCap: true) == .keep(.ledgerUnreadable))
    }

    /// Placement assigned the project to this device. Whatever the folded hold decision says, a
    /// member of the project's own replica set never drops it.
    @Test("A replica set containing self is always a keep")
    func replicaSetContainingSelfIsKept() {
        #expect(evaluate(replicaSet: ["peer-a", "self"]) == .keep(.decisionReplica))
        #expect(evaluate(
            decision: .owner,
            ledgerState: .present(HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: .owner, updatedAt: now)),
            replicaSet: ["self"],
            overCap: true) == .keep(.decisionReplica))
    }

    @Test("Every live writer lane needs a complete nonempty replica set")
    func everyWriterLaneNeedsAReplicaSet() {
        let a = lane("writer-a")
        let b = lane("writer-b", stream: .worktreeSnapshot)
        #expect(evaluate(
            headCount: 2,
            replicaSetsByLane: [a: ["peer-a", "peer-b"]]) == .keep(.replicaSetUnknown))
        #expect(evaluate(
            headCount: 2,
            replicaSetsByLane: [a: ["peer-a", "peer-b"], b: []])
            == .keep(.replicaSetEmpty))
        #expect(evaluate(
            headCount: 1,
            replicaSetsByLane: [lane(nil): ["peer-a"]]) == .keep(.replicaSetUnknown))
    }

    // MARK: - Materialized tenancy (§7.2)

    /// Tenancy is consulted the moment the inventory is known complete — ahead of activity, the
    /// hold decision, the ledger, the heads, replica cover, the grace clock, and both pressure
    /// triggers. Every input below is deliberately set to whatever *would* decide the project's
    /// fate at its own gate; a tenanted project must never reach any of them.
    @Test("A tenanted project is refused before age, pressure, and replica cover")
    func tenancyIsCheckedBeforeEveryOtherGate() {
        func tenanted(
            open: Bool = false,
            lastActiveAt: Date? = Date(timeIntervalSince1970: 1_900_000_000)
        ) -> HydrangeaStorageInventorySnapshot {
            HydrangeaStorageInventorySnapshot(
                capturedAt: now,
                isComplete: true,
                ownedProjectUUIDs: [projectUUID],
                openProjectUUIDs: open ? [projectUUID] : [],
                sessions: [.init(
                    sessionID: "session", projectUUID: projectUUID,
                    isOpen: open, lastActiveAt: lastActiveAt)],
                tenantedProjectUUIDs: [projectUUID])
        }

        // The exact inputs that produce a candidate without tenancy.
        #expect(evaluate() != .keep(.tenanted))
        #expect(evaluate(inventory: tenanted()) == .keep(.tenanted))

        // Past the grace clock, over cap, and under disk pressure at once: still refused.
        #expect(evaluate(
            ledgerState: ledger(unassignedAt: now.addingTimeInterval(-10 * 365 * 86_400)),
            inventory: tenanted(),
            overCap: true,
            diskPressure: true) == .keep(.tenanted))

        // Fully covered elsewhere, in every lane, by connected peers that are not this device.
        #expect(evaluate(
            headCount: 2,
            inventory: tenanted(),
            replicaSetsByLane: [
                lane("writer-a"): ["peer-a", "peer-b"],
                lane("writer-b", stream: .worktreeSnapshot): ["peer-a", "peer-b"],
            ]) == .keep(.tenanted))

        // The project is also relinquished-looking, owner-decided, and pressured — the path that
        // downgrades `.owner` to `.notAssigned` and starts collecting. Tenancy still wins.
        #expect(evaluate(
            decision: .owner,
            ledgerState: .present(HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: .materialized, updatedAt: now)),
            inventory: tenanted(),
            diskPressure: true) == .keep(.tenanted))

        // It outranks the *keep* gates below it too, so the reported reason names the real cause.
        #expect(evaluate(inventory: tenanted(open: true)) == .keep(.tenanted))
        #expect(evaluate(inventory: tenanted(lastActiveAt: nil)) == .keep(.tenanted))
        #expect(evaluate(
            ledgerState: .unreadable("bad"), inventory: tenanted()) == .keep(.tenanted))
        #expect(evaluate(headsDigest: nil, inventory: tenanted()) == .keep(.tenanted))
        #expect(evaluate(replicaSet: nil, inventory: tenanted()) == .keep(.tenanted))
    }

    @MainActor
    @Test("A post-journal prepare failure is recovered without losing the project")
    func postJournalPrepareFailureRecoversHeads() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-post-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        let key = try service.custody.ensureKey(for: project)
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .history, ownerDeviceID: "self",
            ownerGeneration: 1, snapshotSeq: 1, payloadKind: .gitPack, shards: [],
            createdAtMs: 1)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        try await service.store.advanceHead(manifest.head(manifestID: sealed.id))
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: .owner, updatedAt: now))

        let failingStore = HydrangeaShardStore(
            root: root,
            keyProvider: { _ in nil },
            writeHeads: { data, url in
                if url.lastPathComponent == "heads.json" {
                    throw InjectedPostJournalWriteError()
                }
                try data.write(to: url, options: .atomic)
            })
        let digest = try await failingStore.headsDigest(project: project)
        guard case .unreadable = await failingStore.prepareEviction(
            project: project, expectedHeadsDigest: digest)
        else {
            Issue.record("expected the injected post-journal write failure")
            return
        }

        let replacement = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        #expect(await replacement.recoverPendingEvictions() == [project])
        #expect(try await replacement.store.strictHeads(projectUUID: project).isEmpty == false)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(project.uuidString).path,
            isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }
}

private struct InjectedPostJournalWriteError: Error {}
