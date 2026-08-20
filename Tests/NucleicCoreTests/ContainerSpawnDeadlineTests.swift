import Testing

@testable import NucleicCore

@Suite("Container spawn deadlines")
struct ContainerSpawnDeadlineTests {
    @Test func preparationDoesNotExpireAsAnAgentSpawn() {
        #expect(SpawnAttemptPhase.reserving.backendDeadlineNanos == nil)
    }

    @Test func agentExecPhasesRemainBounded() {
        #expect(SpawnAttemptPhase.dialing.backendDeadlineNanos != nil)
        #expect(SpawnAttemptPhase.creating.backendDeadlineNanos != nil)
        #expect(SpawnAttemptPhase.connectingStdio.backendDeadlineNanos != nil)
        #expect(SpawnAttemptPhase.starting.backendDeadlineNanos != nil)
        #expect(SpawnAttemptPhase.awaitingInit.backendDeadlineNanos != nil)
        #expect(SpawnAttemptPhase.running.backendDeadlineNanos == nil)
    }
}
