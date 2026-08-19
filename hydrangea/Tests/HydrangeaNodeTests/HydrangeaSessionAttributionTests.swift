import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTransfer

@testable import HydrangeaNode

private actor Stage75AttributionTransferProbe {
    private var requests: [TransferRequest] = []

    func run(_ request: TransferRequest) { requests.append(request) }
    func snapshot() -> [TransferRequest] { requests }
}

@Suite("Hydrangea session attribution")
struct HydrangeaSessionAttributionTests {
    @Test("legacy rows import exactly and explicit nil remains distinct from a missing row")
    func importsPresenceBearingRows() async throws {
        let rows = [
            HydrangeaLegacySessionAttribution(
                sessionID: "session-b", originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-a", originDeviceID: "origin-a"),
        ]
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionAttribution: try canonical(rows),
        ])
        defer { fixture.remove() }

        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await fixture.coordinator.sessionAttribution(sessionID: "session-a")
        }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await fixture.coordinator.sessionAttributions().map(\.sessionID)
            == ["session-a", "session-b"])
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-b") != nil)
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-b")?.originDeviceID == nil)
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-missing") == nil)
    }

    @Test("origin corrections and row deletions replace the complete legacy map")
    func mutationAndDeletionDualWrite() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionAttribution: try canonical([
                HydrangeaLegacySessionAttribution(
                    sessionID: "session-a", originDeviceID: "origin-old"),
            ]),
        ])
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))

        try await fixture.coordinator.setSessionAttribution(
            sessionID: "session-a", originDeviceID: "origin-new")
        try await fixture.coordinator.setSessionAttribution(
            sessionID: "session-b", originDeviceID: nil)
        var legacy = try await legacyRows(fixture)
        #expect(legacy == [
            HydrangeaLegacySessionAttribution(
                sessionID: "session-a", originDeviceID: "origin-new"),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-b", originDeviceID: nil),
        ])

        try await fixture.coordinator.removeSessionAttribution(sessionID: "session-a")
        legacy = try await legacyRows(fixture)
        #expect(legacy == [HydrangeaLegacySessionAttribution(
            sessionID: "session-b", originDeviceID: nil)])
        try await fixture.coordinator.removeSessionAttribution(sessionID: "session-b")
        #expect(try await legacyRows(fixture).isEmpty)
        #expect(try await fixture.coordinator.sessionAttributions().isEmpty)
    }

    @Test("a downgrade replacement wins over stale node attribution on restart")
    func legacyReplacementWinsRestart() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionAttribution: try canonical([
                HydrangeaLegacySessionAttribution(
                    sessionID: "session-a", originDeviceID: "origin-upgrade"),
            ]),
        ])
        defer { fixture.remove() }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        try await fixture.coordinator.setSessionAttribution(
            sessionID: "session-b", originDeviceID: "origin-stale-node")

        let downgraded = [HydrangeaLegacySessionAttribution(
            sessionID: "session-a", originDeviceID: nil)]
        await fixture.legacyPort.replaceExternally(
            try canonical(downgraded), for: .sessionAttribution)
        let restarted = HydrangeaPersistenceCoordinator(runtime: fixture.runtime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await restarted.sessionAttributions() == downgraded)
        #expect(try await restarted.sessionAttribution(sessionID: "session-b") == nil)
        #expect(try await FileHydrangeaDocumentStore<
            [HydrangeaLegacySessionAttribution]>(
                url: fixture.paths.sessionAttribution).read() == downgraded)
    }

    @Test("rebalance excludes the node attribution overlay instead of the delegate cache")
    func rebalanceUsesPersistedOrigin() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionAttribution: try canonical([
                HydrangeaLegacySessionAttribution(
                    sessionID: "session-managed", originDeviceID: "origin-persisted"),
            ]),
        ])
        defer { fixture.remove() }
        let projectID = ProjectID(rawValue: "project-local")
        let descriptor = ProjectDescriptor(
            projectID: projectID,
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main")
        func presence(_ hostID: String, active: Int) -> RunnerPresence {
            RunnerPresence(
                hostName: hostID,
                kind: .mac,
                canRunAgents: true,
                acceptsMeshDispatch: true,
                activeSessionCount: active,
                maxConcurrent: 8,
                backends: [],
                projects: [descriptor],
                canCreateProjects: true,
                updatedAt: Date(timeIntervalSince1970: 1_704_164_645))
        }
        func peer(_ deviceID: String) -> PeerClient.PeerPresence {
            PeerClient.PeerPresence(
                deviceID: deviceID,
                label: deviceID,
                connected: true,
                canReceiveSessionTransfer: true,
                canAcknowledgeDispatch: true)
        }
        let delegate = FakeDispatchDelegate(
            card: presence("self", active: 6),
            candidates: [HydrangeaRebalanceCandidate(
                sessionID: SessionID(rawValue: "session-managed"),
                title: "Managed",
                projectID: projectID,
                backend: nil,
                originDeviceID: "origin-stale-delegate",
                cloneURL: "https://example.test/repo.git")])
        let runtime = NodeTestRuntime(
            persistenceRuntime: fixture.runtime,
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            peer("origin-persisted"), peer("eligible-peer"),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 2 { await Task.yield() }
        await node.seedRunnerPresence([
            "origin-persisted": presence("origin-persisted", active: 0),
            "eligible-peer": presence("eligible-peer", active: 3),
        ])
        let probe = Stage75AttributionTransferProbe()
        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().map(\.destinationDeviceID) == ["eligible-peer"])
        await node.stop()
    }

    private func legacyRows(
        _ fixture: NodeTestPersistenceImportFixture
    ) async throws -> [HydrangeaLegacySessionAttribution] {
        let bytes = try #require(
            await fixture.legacyPort.document(for: .sessionAttribution))
        return try JSONDecoder().decode(
            [HydrangeaLegacySessionAttribution].self, from: bytes)
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
