import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

/// The node-owned lock authority under concurrency (HYDRANGEA_SDK_DESIGN phase 3 §10.4): two
/// devices racing one session id, the locality snapshot that must never be cached across
/// decisions, the §13.12 clear-after-quiesce ordering, and a producer that stops mid-acquire.
///
/// Every race here is built from suspension gates, never from sleeps: the interleaving is chosen by
/// the test, so a regression fails every run rather than one in fifty.
@Suite("HydrangeaNode Phase 3 lock authority races")
struct HydrangeaNodeLockAuthorityRaceTests {

    @Test("two devices racing one session id leave the map and the refusals agreeing")
    func twoDevicesRacingOneSessionIDAgreeWithTheRefusals() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let gate = NodeTestSuspensionGate()
        let engine = HydrangeaLockManager()
        let dataSource = LockRaceDataSource(
            gate: gate, preparationOutcomes: ["remote-session": .clean])
        let authority = lockRaceAuthority(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        let request = lockRaceRequest(session: "remote-session", project: projectUUID)

        // Both acquires park inside the ONE locality fetch each decision takes, so neither has
        // recorded an origin when the other starts — the window §17.5's second refusal cannot see.
        async let first = authority.acquire(request, from: "device-1")
        async let second = authority.acquire(request, from: "device-2")
        await gate.waitUntilReached(2)
        await gate.release()
        let outcomes = await [first, second]

        // At least one device holds; the loser either lost the map race or was refused by the
        // second refusal, and both orderings are honest. What must NOT vary is the agreement
        // between the recorded origin and who is allowed to release.
        #expect(outcomes.contains(.granted))
        #expect(await engine.heldPaths(session) == ["Sources"])
        let owner = try #require(await authority.remoteLockSessions[session]?.deviceID)
        #expect(owner == "device-1" || owner == "device-2")

        let loser = owner == "device-1" ? "device-2" : "device-1"
        await authority.release(
            lockRaceRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: loser)
        #expect(await engine.heldPaths(session) == ["Sources"])
        await authority.release(
            lockRaceRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: owner)
        #expect(await engine.heldPaths(session).isEmpty)
        #expect(await authority.sessionIsRemote(session) == false)
    }

}

// MARK: - Fixtures

/// A data source whose locality fetch parks on a gate, which is what opens the window two racing
/// decisions need. Everything else is the minimum a lock decision touches.
private actor LockRaceDataSource: HydrangeaDurabilityDataSource {
    private let gate: NodeTestSuspensionGate?
    private var contexts: [HydrangeaLockContext]
    private let preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome]
    private var lockContextCalls = 0

    init(
        gate: NodeTestSuspensionGate? = nil,
        contexts: [HydrangeaLockContext] = [],
        preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome] = [:]
    ) {
        self.gate = gate
        self.contexts = contexts
        self.preparationOutcomes = preparationOutcomes
    }

    func capturableSessions() async -> [HydrangeaService.SessionInput] { [] }
    func projectInputs() async -> [HydrangeaService.ProjectInput] { [] }
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] { [] }

    func lockContexts() async -> [HydrangeaLockContext] {
        lockContextCalls += 1
        let captured = contexts
        if let gate { await gate.wait() }
        return captured
    }

    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        HydrangeaLockPreparationBatchResult(items: batch.items.map { item in
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: item.sessionID,
                outcome: preparationOutcomes[item.sessionID] ?? .failed(reason: "not staged"))
        })
    }

    func lockContextCallCount() -> Int { lockContextCalls }
}

private func lockRaceAuthority(
    engine: HydrangeaLockManager,
    durability: any HydrangeaDurabilityDataSource
) -> HydrangeaLockAuthority {
    let provider = HydrangeaOwnerDeviceIDProvider()
    provider.install("host-A")
    return HydrangeaLockAuthority(
        engine: engine, durability: durability,
        runtimeBox: HydrangeaDurabilityRuntimeBox(), ownerDeviceIDProvider: provider)
}

private func lockRaceRequest(
    session: String, project: UUID, paths: [String]? = ["Sources"]
) -> HydrangeaLockRequest {
    HydrangeaLockRequest(
        requestID: "request-\(session)",
        projectUUID: project,
        domainRef: "main",
        sessionID: session,
        paths: paths)
}

