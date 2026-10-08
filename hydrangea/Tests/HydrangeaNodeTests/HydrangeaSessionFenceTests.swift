import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// One host's session rows, reduced to their stamps. The compare-and-set mirrors the contract
/// `HydrangeaSessionOwnershipPersistence` requires of a real store.
private actor InMemorySessionOwnership: HydrangeaSessionOwnershipPersistence {
    private var stamps: [SessionID: SessionOwnership] = [:]

    func seed(_ id: SessionID, _ stamp: SessionOwnership) { stamps[id] = stamp }

    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { stamps[id] }

    func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership? {
        guard let current = stamps[id] else { return nil }
        if claim.outranks(current) { stamps[id] = claim }
        return stamps[id]
    }
}

/// A store where another writer's stamp lands after the fence reads and before it writes.
private actor RacingSessionOwnership: HydrangeaSessionOwnershipPersistence {
    private var stored: SessionOwnership
    private var rival: SessionOwnership?

    init(stored: SessionOwnership, rival: SessionOwnership) {
        self.stored = stored
        self.rival = rival
    }

    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { stored }

    func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership? {
        if let rival, rival.outranks(stored) { stored = rival }
        rival = nil
        if claim.outranks(stored) { stored = claim }
        return stored
    }
}

@Suite struct HydrangeaSessionFenceTests {
    private let session = SessionID(rawValue: "session-1")

    private func host(
        _ deviceID: String, holding stamp: SessionOwnership?
    ) async -> (HydrangeaSessionFence, InMemorySessionOwnership) {
        let store = InMemorySessionOwnership()
        if let stamp { await store.seed(session, stamp) }
        return (HydrangeaSessionFence(localDeviceID: deviceID, persistence: store), store)
    }

    @Test func claimAdvancesOneGenerationAboveTheStoredStamp() async throws {
        let (fence, store) = await host("mac-b", holding: .baseline(ownerDeviceID: "mac-a"))
        let won = SessionOwnership(ownerDeviceID: "mac-b", generation: 2)
        #expect(try await fence.claim(sessionID: session) == .won(won))
        #expect(try await store.sessionOwnership(id: session) == won)
        #expect(try await fence.mayRun(sessionID: session))
    }

    @Test func storeNeverMovesBackwards() async throws {
        let (_, store) = await host(
            "mac-a", holding: SessionOwnership(ownerDeviceID: "mac-c", generation: 5))
        let stale = SessionOwnership(ownerDeviceID: "mac-b", generation: 4)
        let kept = SessionOwnership(ownerDeviceID: "mac-c", generation: 5)
        #expect(try await store.claimSession(id: session, stale, at: .now) == kept)
    }

    @Test func returningOriginalIsSupersededAndMayNotRun() async throws {
        // mac-a owned the session, was partitioned, and mac-b claimed it meanwhile.
        let (original, store) = await host("mac-a", holding: .baseline(ownerDeviceID: "mac-a"))
        let claim = SessionOwnership(ownerDeviceID: "mac-b", generation: 2)

        #expect(try await original.observe(sessionID: session, claim) == .superseded(claim))
        #expect(try await store.sessionOwnership(id: session) == claim)
        #expect(try await !original.mayRun(sessionID: session))
        // Seeing the same stamp again changes nothing.
        #expect(try await original.observe(sessionID: session, claim) == .current)
    }

    @Test func bystanderRecordsANewerStampWithoutDemoting() async throws {
        let (bystander, store) = await host("mac-c", holding: .baseline(ownerDeviceID: "mac-a"))
        let claim = SessionOwnership(ownerDeviceID: "mac-b", generation: 2)
        #expect(try await bystander.observe(sessionID: session, claim) == .recorded(claim))
        #expect(try await store.sessionOwnership(id: session) == claim)
    }

    @Test func staleObservationIsIgnored() async throws {
        let held = SessionOwnership(ownerDeviceID: "mac-b", generation: 3)
        let (fence, _) = await host("mac-b", holding: held)
        let stale = SessionOwnership(ownerDeviceID: "mac-a", generation: 2)
        #expect(try await fence.observe(sessionID: session, stale) == .current)
        #expect(try await fence.mayRun(sessionID: session))
    }

    @Test func simultaneousClaimsResolveToTheLowerDeviceID() async throws {
        // Both survivors saw generation 1 and claimed generation 2 at once.
        let baseline = SessionOwnership.baseline(ownerDeviceID: "mac-dead")
        let (low, _) = await host("mac-a", holding: baseline)
        let (high, _) = await host("mac-b", holding: baseline)
        guard case .won(let lowStamp) = try await low.claim(sessionID: session),
              case .won(let highStamp) = try await high.claim(sessionID: session)
        else {
            Issue.record("each claim should win against its own store")
            return
        }
        #expect(lowStamp.generation == highStamp.generation)

        // The gossip crosses: the higher device ID steps down, the lower keeps the session.
        #expect(try await low.observe(sessionID: session, highStamp) == .current)
        #expect(try await high.observe(sessionID: session, lowStamp) == .superseded(lowStamp))
        #expect(try await low.mayRun(sessionID: session))
        #expect(try await !high.mayRun(sessionID: session))
    }

    @Test func claimLosesToARivalThatLandsBetweenReadAndWrite() async throws {
        let rival = SessionOwnership(ownerDeviceID: "mac-a", generation: 2)
        let store = RacingSessionOwnership(
            stored: .baseline(ownerDeviceID: "mac-dead"), rival: rival)
        let fence = HydrangeaSessionFence(localDeviceID: "mac-b", persistence: store)
        #expect(try await fence.claim(sessionID: session) == .lost(rival))
        #expect(try await !fence.mayRun(sessionID: session))
    }

    @Test func observationJudgesByTheStoredResult() async throws {
        // mac-a sees mac-b's claim, but mac-c's higher claim lands first: still superseded, and
        // the verdict names mac-c.
        let rival = SessionOwnership(ownerDeviceID: "mac-c", generation: 3)
        let store = RacingSessionOwnership(stored: .baseline(ownerDeviceID: "mac-a"), rival: rival)
        let fence = HydrangeaSessionFence(localDeviceID: "mac-a", persistence: store)
        let observed = SessionOwnership(ownerDeviceID: "mac-b", generation: 2)
        #expect(try await fence.observe(sessionID: session, observed) == .superseded(rival))
    }

    @Test func untrackedSessionHasNothingToFence() async throws {
        let (fence, _) = await host("mac-a", holding: nil)
        let stamp = SessionOwnership(ownerDeviceID: "mac-b", generation: 2)
        #expect(try await fence.observe(sessionID: session, stamp) == .untracked)
        #expect(try await fence.claim(sessionID: session) == .untracked)
        #expect(try await !fence.mayRun(sessionID: session))
    }
}
