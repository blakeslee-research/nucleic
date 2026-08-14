import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite("HydrangeaNode rollout", .serialized, .isolatedContainerSettings)
struct HydrangeaNodeRolloutTests {
    @Test func resolverPrecedenceIsEnvironmentThenDefaultsThenReplicationProducer() {
        let defaults = EphemeralDefaults()
        // Checkpoint 2c cleanup step 1 (2026-08-14): with nothing persisted the app ships the
        // node-owned replication producer. `.client`/`.server` remain selectable as the rollback.
        #expect(HydrangeaNodeRollout.resolve(
            environment: [:], defaults: defaults) == .replicationProducer)

        for checkpoint in [HydrangeaNodeRollout.legacy, .server, .client, .replicationProducer] {
            defaults.set(checkpoint.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)
            #expect(HydrangeaNodeRollout.resolve(
                environment: [:], defaults: defaults) == checkpoint)
        }

        for checkpoint in [HydrangeaNodeRollout.legacy, .server, .client, .replicationProducer] {
            let environment = [HydrangeaNodeRollout.environmentKey: checkpoint.rawValue]
            #expect(HydrangeaNodeRollout.resolve(
                environment: environment,
                defaults: defaults) == checkpoint)
        }
    }

    @Test func invalidEnvironmentFailsClosedInsteadOfFallingThrough() {
        let defaults = EphemeralDefaults()
        defaults.set(HydrangeaNodeRollout.server.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)

        #expect(HydrangeaNodeRollout.resolve(
            environment: [HydrangeaNodeRollout.environmentKey: "future-checkpoint"],
            defaults: defaults) == .legacy)
    }

    @Test("Compiled ownership checkpoints pass through", arguments: [
        HydrangeaNodeRollout.legacy,
        HydrangeaNodeRollout.server,
        HydrangeaNodeRollout.client,
        HydrangeaNodeRollout.replicationProducer,
    ])
    func compiledCheckpointsPassThrough(_ checkpoint: HydrangeaNodeRollout) {
        let defaults = EphemeralDefaults()
        defaults.set(checkpoint.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == checkpoint)
        #expect(HydrangeaNodeRollout.resolve(
            environment: [HydrangeaNodeRollout.environmentKey: checkpoint.rawValue],
            defaults: EphemeralDefaults()) == checkpoint)
    }

    /// The in-process test override takes precedence over environment/defaults, but it is not a
    /// way around the compiled ceiling: it goes through the same clamp as every persisted choice.
    @Test("The task-local override uses the compiled ceiling")
    func taskLocalOverrideUsesTheCompiledCeiling() {
        let defaults = EphemeralDefaults()
        defaults.set(
            HydrangeaNodeRollout.legacy.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)

        // Compiled checkpoints pass through, and beat the persisted default.
        for checkpoint in [
            HydrangeaNodeRollout.legacy, .server, .client, .replicationProducer,
        ] {
            #expect(HydrangeaNodeRollout.resolve(
                override: checkpoint, environment: [:], defaults: defaults) == checkpoint)
        }

        // No override falls back to the environment/defaults chain unchanged.
        #expect(HydrangeaNodeRollout.resolve(
            override: nil, environment: [:], defaults: defaults) == .legacy)
    }

    @Test func appStoreSnapshotsSelectionAtLaunch() async throws {
        let defaults = EphemeralDefaults()
        defaults.set(
            HydrangeaNodeRollout.server.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)
        let launchRollout = HydrangeaNodeRollout.resolve(
            environment: [:], defaults: defaults)

        let fixture = try await AppStoreHydrangeaFixture(rollout: launchRollout)
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaNodeRollout == .server)

        defaults.set(
            HydrangeaNodeRollout.legacy.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(
            environment: [:], defaults: defaults) == .legacy)
        #expect(fixture.store.hydrangeaNodeRollout == .server)
    }
}
