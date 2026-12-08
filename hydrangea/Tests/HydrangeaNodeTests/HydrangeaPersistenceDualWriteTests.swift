import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("Hydrangea persistence dual writes")
struct HydrangeaPersistenceDualWriteTests {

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

}
