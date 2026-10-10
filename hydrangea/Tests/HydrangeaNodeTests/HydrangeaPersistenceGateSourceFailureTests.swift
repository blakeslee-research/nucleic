import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// §7.4 step 2 requires "all eight §6 source IDs verified"; §6.3 makes rollback selector-less:
/// "requires every one `verified` — no `unused`, missing or extra source — before consumers are
/// admitted". The positive half is asserted by every round-trip suite; this suite proves the
/// negative half for each source individually: one unverifiable source keeps the whole gate and
/// that source's consumers closed, never regenerates the host key, and a retry after the fault
/// clears verifies all eight again.
@Suite("Hydrangea persistence gate: every source is required", .serialized)
struct HydrangeaPersistenceGateSourceFailureTests {
    @Test(
        "one unverifiable source keeps serverPrerequisites closed until a retry verifies all eight",
        arguments: HydrangeaPersistenceSourceID.allCases)
    func oneBadSourceClosesTheGate(source: HydrangeaPersistenceSourceID) async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let run = fixture.makeRun()
        try await inject(source, into: fixture)

        #expect(await run.coordinator.prepareAndRequireVerified(.serverPrerequisites) == false)
        #expect(await run.coordinator.requireVerified(.serverPrerequisites) == false)
        let failed = try #require(await run.coordinator.status(for: source))
        #expect(failed.state == .failed)
        #expect(failed.failure?.code == .verificationFailed)
        let statuses = await run.coordinator.statuses()
        #expect(statuses.count == 8)
        #expect(Set(statuses.map(\.source)) == Set(HydrangeaPersistenceSourceID.allCases))
        #expect(statuses.allSatisfy { $0.state != .unused })
        try await expectConsumersClosed(for: source, run: run)
        #expect(fixture.generator.count == 0, "\(source.rawValue): a host key was generated")

        try await clear(source, in: fixture)
        #expect(await run.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await run.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        try gateAssertHostKey(fixture, expected: fixture.seed.identityA, leg: source.rawValue)
        try gateAssertSentinels(fixture)
    }

    @Test("a source that verifies on one start and fails on the next re-closes its consumers")
    func previouslyVerifiedSourceFailsClosedOnRestart() async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let importedIdentity = try #require(
            fixture.nodeSecrets.stored(account: GateFrozen.identityAccount))

        // A restart where the downgraded build left the legacy host identity unreadable.
        fixture.legacySecrets.failReads(for: GateFrozen.identityAccount)
        let restarted = fixture.makeRun()
        #expect(await restarted.coordinator.prepareAndRequireVerified(.serverPrerequisites) == false)
        #expect(await restarted.coordinator.status(for: .hostIdentity)?.state == .failed)
        #expect(fixture.generator.count == 0)
        fixture.legacySecrets.clearFaults()
        #expect(fixture.nodeSecrets.stored(account: GateFrozen.identityAccount)
            == importedIdentity)

        #expect(await restarted.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        try gateAssertHostKey(fixture, expected: fixture.seed.identityA, leg: "restart")
    }

    private func inject(
        _ source: HydrangeaPersistenceSourceID, into fixture: GateRealMediaFixture
    ) async throws {
        switch source {
        case .meshDispatch:
            await fixture.legacyDispatch.setFailReads(true)
        case .hostIdentity:
            fixture.legacySecrets.failReads(for: GateFrozen.identityAccount)
        case .relayCredential:
            #expect(fixture.legacySecrets.writeSecret(
                service: nil, account: GateFrozen.relayAccount,
                data: Data("no-separator".utf8)) == .success)
        case .sessionAttribution, .sessionMirror, .settings, .credentialTombstones,
            .pairedDevices:
            await fixture.port.failReads(for: source)
        }
    }

    private func clear(
        _ source: HydrangeaPersistenceSourceID, in fixture: GateRealMediaFixture
    ) async throws {
        switch source {
        case .meshDispatch:
            await fixture.legacyDispatch.setFailReads(false)
        case .hostIdentity:
            fixture.legacySecrets.clearFaults()
        case .relayCredential:
            #expect(fixture.legacySecrets.writeSecret(
                service: nil, account: GateFrozen.relayAccount,
                data: fixture.seed.relayA) == .success)
        case .sessionAttribution, .sessionMirror, .settings, .credentialTombstones,
            .pairedDevices:
            await fixture.port.allowReads(for: source)
        }
    }

    private func expectConsumersClosed(
        for source: HydrangeaPersistenceSourceID, run: GateRun
    ) async throws {
        switch source {
        case .sessionAttribution:
            await #expect(throws: HydrangeaPersistenceError.self) {
                _ = try await run.coordinator.sessionAttributions()
            }
        case .sessionMirror:
            await #expect(throws: HydrangeaPersistenceError.self) {
                _ = try await run.coordinator.sessionMirrors()
            }
        case .settings:
            await #expect(throws: HydrangeaPersistenceError.self) {
                _ = try await run.coordinator.settingsSnapshot()
            }
        case .credentialTombstones:
            await #expect(throws: HydrangeaPersistenceError.self) {
                _ = try await run.coordinator.credentialTombstones()
            }
        case .meshDispatch:
            await #expect(throws: StartupGatedMeshDispatchStore.Error.startupIncomplete) {
                _ = try await run.gatedDispatch.queuedMeshDispatches()
            }
        case .hostIdentity:
            guard case .failure = run.runtime.identitySecretStore.readSecret(
                service: nil, account: GateFrozen.identityAccount)
            else {
                Issue.record("the identity facade served while its source was unverified")
                return
            }
        case .relayCredential:
            guard case .failure = run.runtime.relaySecretStore.readSecret(
                service: nil, account: GateFrozen.relayAccount)
            else {
                Issue.record("the relay facade served while its source was unverified")
                return
            }
        case .pairedDevices:
            // The roster has no pre-enable facade; the gate state above is its whole surface.
            break
        }
    }
}
