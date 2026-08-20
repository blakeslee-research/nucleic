import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("Hydrangea persistence dual writes")
struct HydrangeaPersistenceDualWriteTests {
    @Test("all eight source identities verify and every document facade is closed before prepare")
    func exactGateTableAndPreEnableFacades() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture()
        defer { fixture.remove() }

        await expectNotPrepared { _ = try await fixture.coordinator.sessionAttributions() }
        await expectNotPrepared {
            _ = try await fixture.coordinator.sessionAttribution(sessionID: "pre-enable")
        }
        await expectNotPrepared { _ = try await fixture.coordinator.sessionMirrors() }
        await expectNotPrepared { _ = try await fixture.coordinator.settingsSnapshot() }
        await expectNotPrepared { _ = try await fixture.coordinator.credentialTombstones() }
        await expectNotPrepared {
            try await fixture.coordinator.setSessionAttribution(
                sessionID: "pre-enable", originDeviceID: "origin")
        }
        await expectNotPrepared {
            try await fixture.coordinator.removeSessionAttribution(sessionID: "pre-enable")
        }
        await expectNotPrepared {
            try await fixture.coordinator.replaceSessionMirrors([
                mirror("pre-enable", host: "runner"),
            ])
        }
        await expectNotPrepared {
            try await fixture.coordinator.upsertSessionMirror(
                mirror("pre-enable", host: "runner"))
        }
        await expectNotPrepared {
            _ = try await fixture.coordinator.applySettings(HydrangeaSettingsPatch(
                diskCapGiB: 4))
        }
        await expectNotPrepared {
            _ = try await fixture.coordinator.recordCredentialTombstones([
                CredentialTombstone(
                    kind: .claudeOAuth,
                    deletedAt: Date(timeIntervalSince1970: 1_800_000_001),
                    originDeviceID: "origin"),
            ])
        }

        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        let states = await fixture.coordinator.statuses()
        let expectedSources: Set<HydrangeaPersistenceSourceID> = [
            .meshDispatch,
            .sessionAttribution,
            .sessionMirror,
            .settings,
            .credentialTombstones,
            .pairedDevices,
            .hostIdentity,
            .relayCredential,
        ]
        #expect(expectedSources.count == 8)
        #expect(Set(states.map(\.source)) == expectedSources)
        #expect(states.count == 8)
        #expect(states.allSatisfy { $0.state == .verified })
        #expect(states.allSatisfy { $0.state != .unused })
    }

    @Test("primary and intent are durable before a failed legacy mirror, then startup lets legacy win")
    func primaryFirstFailureAndJournalRecovery() async throws {
        let old = mirror("session-old", host: "runner-a")
        let updated = mirror("session-new", host: "runner-b")
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionMirror: try canonical([old]),
        ])
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))

        await fixture.legacyPort.failReplacements(for: .sessionMirror)
        await #expect(throws: HydrangeaPersistenceError.self) {
            try await fixture.coordinator.replaceSessionMirrors([updated])
        }
        #expect((await fixture.coordinator.status(for: .sessionMirror))?.state == .failed)
        #expect(try await FileHydrangeaDocumentStore<[HydrangeaSessionMirror]>(
            url: fixture.paths.sessionMirrors).read() == [updated])
        #expect(try await fixture.legacyPort.document(for: .sessionMirror) == canonical([old]))

        let journalStore = FileHydrangeaDocumentStore<HydrangeaRollbackJournal>(
            url: fixture.paths.rollbackJournal)
        let journal = try #require(try await journalStore.read())
        let entry = try #require(journal.entries.first { $0.source == .sessionMirror })
        let intended = try JSONDecoder().decode(
            HydrangeaJournaledDocument.self, from: entry.intendedDocument)
        let intendedBytes = try canonical([updated])
        #expect(intended.document == intendedBytes)

        await fixture.legacyPort.allowReplacements(for: .sessionMirror)
        let restarted = HydrangeaPersistenceCoordinator(runtime: fixture.runtime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await restarted.sessionMirrors() == [old])
        #expect(try await journalStore.read() == nil)
    }

    @Test("a live document verification failure tears down the committed generation before return")
    func liveFailureSynchronouslyTearsDownNode() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionMirror: try canonical([mirror("session-old", host: "runner-a")]),
        ])
        defer { fixture.remove() }
        let runtime = NodeTestRuntime(persistenceRuntime: fixture.runtime)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        #expect(runtime.snapshot().hosts.count == 1)

        await fixture.legacyPort.failReplacements(for: .sessionMirror)
        await #expect(throws: HydrangeaPersistenceError.self) {
            try await node.replaceSessionMirrors([
                mirror("session-new", host: "runner-b"),
            ])
        }

        let after = runtime.snapshot()
        #expect(after.hosts.count == 1)
        #expect(after.hosts[0].stopCalls == 1)
        #expect(after.clients.first?.stopCalls == 1)
        #expect((await node.diagnostics.persistenceStatus(for: .sessionMirror))?.state == .failed)
    }

    @Test("an unverified tombstone source makes the handler refuse to answer")
    func credentialTombstoneHandlerFailsClosed() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture()
        defer { fixture.remove() }
        let runtime = NodeTestRuntime(persistenceRuntime: fixture.runtime)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        #expect(await node.hostCredentialTombstones(generationID: 1) == [])
        #expect(await runtime.bridge(generation: 1).credentialTombstones() == [])

        let failureGate = NodeTestSuspensionGate()
        await node.persistenceCoordinator.setLiveFailureHandler { source, _ in
            guard source == .credentialTombstones else { return }
            await failureGate.wait()
        }
        await fixture.legacyPort.failReplacements(for: .credentialTombstones)
        let mutation = Task {
            try await node.persistenceCoordinator.recordCredentialTombstones([
                CredentialTombstone(
                    kind: .codexAuth,
                    deletedAt: Date(timeIntervalSince1970: 1_800_000_009),
                    originDeviceID: "device-a"),
            ])
        }
        await failureGate.waitUntilReached()
        #expect((await node.persistenceCoordinator.status(for: .credentialTombstones))?.state
            == .failed)
        #expect(await node.hostCredentialTombstones(generationID: 1) == nil)
        #expect(await runtime.bridge(generation: 1).credentialTombstones() == nil)
        await failureGate.release()
        await #expect(throws: HydrangeaPersistenceError.self) {
            try await mutation.value
        }
    }

    @Test("mirror deletion, settings presence, and newest tombstones round trip to rollback media")
    func documentSemanticsRoundTrip() async throws {
        let oldStone = CredentialTombstone(
            kind: .claudeOAuth,
            deletedAt: Date(timeIntervalSince1970: 1_800_000_010),
            originDeviceID: "device-a")
        let settings = try HydrangeaLegacySettingsDocument(
            storageMode: .all,
            diskCapGiB: 8,
            snapshotSeconds: nil,
            relayAllowed: false,
            paranoidMode: nil)
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionMirror: try canonical([mirror("session-old", host: "runner-a")]),
            .settings: try canonical(settings),
            .credentialTombstones: try canonical([oldStone]),
        ])
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))

        try await fixture.coordinator.replaceSessionMirrors([])
        #expect(await fixture.legacyPort.document(for: .sessionMirror) == nil)
        #expect(try await fixture.coordinator.sessionMirrors().isEmpty)

        let changed = try await fixture.coordinator.applySettings(HydrangeaSettingsPatch(
            diskCapGiB: 16,
            reset: [.storageMode, .relayAllowed]))
        #expect(changed.storageMode == HydrangeaNodeSettings.storageModeDefault)
        #expect(changed.diskCapGiB == 16)
        #expect(changed.relayAllowed == HydrangeaNodeSettings.relayAllowedDefault)
        #expect(changed.revision == 1)
        let legacySettingsData = try #require(
            await fixture.legacyPort.document(for: .settings))
        let legacySettings = try JSONDecoder().decode(
            HydrangeaLegacySettingsDocument.self, from: legacySettingsData)
        #expect(legacySettings.storageMode == nil)
        #expect(legacySettings.diskCapGiB == 16)
        #expect(legacySettings.relayAllowed == nil)

        let newerStone = CredentialTombstone(
            kind: .claudeOAuth,
            deletedAt: Date(timeIntervalSince1970: 1_800_000_020),
            originDeviceID: "device-b")
        let olderReplay = CredentialTombstone(
            kind: .claudeOAuth,
            deletedAt: Date(timeIntervalSince1970: 1_800_000_000),
            originDeviceID: "device-c")
        #expect(try await fixture.coordinator.recordCredentialTombstones([newerStone])
            == [newerStone])
        #expect(try await fixture.coordinator.recordCredentialTombstones([olderReplay]).isEmpty)
        let legacyTombstoneData = try #require(
            await fixture.legacyPort.document(for: .credentialTombstones))
        #expect(try JSONDecoder().decode(
            [CredentialTombstone].self, from: legacyTombstoneData) == [newerStone])

        let restarted = HydrangeaPersistenceCoordinator(runtime: fixture.runtime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await restarted.sessionMirrors().isEmpty)
        #expect(try await restarted.credentialTombstones() == [newerStone])
        #expect(try await restarted.settingsSnapshot() == changed)
    }

    private func mirror(_ sessionID: String, host: String) -> HydrangeaSessionMirror {
        HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: sessionID),
            originProjectID: ProjectID(rawValue: "project-local"),
            hostID: host,
            summary: nil,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_001))
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func expectNotPrepared<T>(
        _ operation: () async throws -> T
    ) async {
        do {
            _ = try await operation()
            Issue.record("document facade unexpectedly served before preparation")
        } catch let error as HydrangeaPersistenceError {
            guard case .notPrepared = error else {
                Issue.record("unexpected persistence error: \(error)")
                return
            }
        } catch {
            Issue.record("unexpected facade error: \(error)")
        }
    }
}
