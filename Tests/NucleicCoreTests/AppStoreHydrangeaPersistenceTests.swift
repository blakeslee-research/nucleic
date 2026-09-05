import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

@MainActor
@Suite(
    "AppStore Hydrangea persistence", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreHydrangeaPersistenceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("production composition activates all eight gates through the injected adapter")
    func productionCompositionActivatesDocuments() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        #expect(verifyingDefaults.defaults === UserDefaults.standard)
        #expect(!verifyingDefaults.persistentDomainName.isEmpty)

        let project = Project(
            id: ProjectID(rawValue: "project-persistence"),
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main",
            createdAt: now)
        let session = Session(
            id: SessionID(rawValue: "session-persistence"),
            projectID: project.id,
            backend: .claudeCode,
            title: "Imported",
            transcriptPath: "/tmp/session-persistence.jsonl",
            createdAt: now,
            updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(session)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue,
                originDeviceID: "origin-imported"))

        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await node.sessionMirrors()
        }
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let states = await node.diagnostics.persistenceStatuses()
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
        #expect(try await node.sessionAttribution(sessionID: session.id)?.originDeviceID
            == "origin-imported")
        #expect(try await node.sessionMirrors().isEmpty)
        #expect(try await node.persistedCredentialTombstones().isEmpty)
        #expect(try await node.settings() == .defaults)

        try await node.setSessionAttribution(
            sessionID: session.id, originDeviceID: "origin-updated")
        #expect(try await fixture.database.hydrangeaSessionAttributions().first?
            .originDeviceID == "origin-updated")
    }

    @Test("session create and delete route attribution through the verified node facade")
    func createAndDeleteAttributionHooks() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        clearLegacyDefaults(verifyingDefaults.defaults)
        defer { clearLegacyDefaults(verifyingDefaults.defaults) }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let project = try #require(await fixture.store.addProject(
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main"))

        let sessionID = try await fixture.store.createSession(
            in: project,
            title: "Remote origin",
            useWorktree: false,
            startRun: false,
            hydrangeaOriginDeviceID: "origin-phone")
        #expect(try await node.sessionAttribution(sessionID: sessionID)?.originDeviceID
            == "origin-phone")
        #expect(try await fixture.database.hydrangeaSessionAttributions().first(where: {
            $0.sessionID == sessionID.rawValue
        })?.originDeviceID == "origin-phone")

        // The node overlay, not the stale in-memory Session field, feeds scheduling inputs.
        try await node.setSessionAttribution(
            sessionID: sessionID, originDeviceID: "origin-corrected")
        let candidates = await fixture.store.nodeRebalanceCandidates()
        #expect(candidates.first(where: { $0.sessionID == sessionID })?.originDeviceID
            == "origin-corrected")

        await fixture.store.deleteSession(sessionID)
        #expect(try await node.sessionAttribution(sessionID: sessionID) == nil)
        #expect(!((try await node.sessionAttributions()).contains {
            $0.sessionID == sessionID.rawValue
        }))
    }

    @Test("session creation reconciles with a transfer committed before activation attribution")
    func concurrentCreateAndTransferActivationPreserveBothAttributions() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        clearLegacyDefaults(verifyingDefaults.defaults)
        defer { clearLegacyDefaults(verifyingDefaults.defaults) }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let project = try #require(await fixture.store.addProject(
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main"))
        let activationGate = AppNodeSuspensionGate()
        defer { Task { await activationGate.release() } }
        let transferPersistence = SessionMetadataTransferPersistence(
            fixture.database
        ) { sessionID, originDeviceID in
            await activationGate.wait()
            try await node.setSessionAttribution(
                sessionID: sessionID, originDeviceID: originDeviceID)
        }
        let transferredID = SessionID(rawValue: "session-transferred")
        let activation = TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: "transfer-attribution-race",
                sourceDeviceID: "source-device",
                record: SessionTransferRecord(
                    sessionID: transferredID,
                    backend: .claudeCode,
                    backendSessionID: nil,
                    title: "Transferred",
                    branch: "nucleic/transferred",
                    baseSHA: "base",
                    model: nil,
                    effort: nil,
                    lastSeq: 0,
                    createdAt: now,
                    hydrangeaOriginDeviceID: "origin-transfer"),
                project: TransferDestinationProject(
                    projectID: project.id,
                    root: URL(fileURLWithPath: fixture.repo.root),
                    defaultBranch: "main",
                    worktreeBase: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("worktrees"),
                    transcriptsRoot: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("transferred"),
                    branch: "nucleic/transferred",
                    baseSHA: "base"),
                transcriptURL: URL(fileURLWithPath: fixture.repo.root)
                    .appendingPathComponent("transferred.jsonl"),
                payloads: [],
                effectiveBackendSessionID: nil,
                nativeTranscriptPath: nil,
                revertEpoch: 0,
                stagedAt: now),
            status: .idle,
            activatedAt: now)

        let activationTask = Task {
            try await transferPersistence.activateDestination(activation)
        }
        await activationGate.waitUntilReached()
        let createdID = try await fixture.store.createSession(
            in: project,
            title: "Created concurrently",
            useWorktree: false,
            startRun: false,
            hydrangeaOriginDeviceID: "origin-created")
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: fixture.store.hydrangeaDurabilityStoreRoot)
        let primaryStore = FileHydrangeaDocumentStore<
            [HydrangeaLegacySessionAttribution]
        >(url: paths.sessionAttribution)
        let adoptedRows = try #require(try await primaryStore.read())
        #expect(adoptedRows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(adoptedRows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")
        let adoptedBytes = try canonical(adoptedRows)
        let adoptedMarker = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        #expect(adoptedMarker.fingerprint == persistenceFingerprint(adoptedBytes))
        #expect(adoptedMarker.destinationFingerprint == persistenceFingerprint(adoptedBytes))
        #expect(adoptedMarker.recordCount == 2)
        #expect(adoptedMarker.byteCount == adoptedBytes.count)

        await activationGate.release()
        try await activationTask.value

        let rows = try await node.sessionAttributions()
        #expect(rows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(rows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")
        let databaseRows = try await fixture.database.hydrangeaSessionAttributions()
        #expect(databaseRows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(databaseRows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")

        let primaryBeforeRestart = try await primaryStore.read()
        let markerBeforeRestart = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        let restarted = HydrangeaPersistenceCoordinator(
            runtime: fixture.store.hydrangeaPersistenceRuntime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await restarted.sessionAttributions() == rows)
        #expect(try await primaryStore.read() == primaryBeforeRestart)
        #expect(try await fixture.database.hydrangeaSessionAttributions() == databaseRows)
        let markerAfterRestart = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        #expect(markerAfterRestart.fingerprint == markerBeforeRestart.fingerprint)
        #expect(markerAfterRestart.destinationFingerprint
            == markerBeforeRestart.destinationFingerprint)
        #expect(markerAfterRestart.recordCount == markerBeforeRestart.recordCount)
        #expect(markerAfterRestart.byteCount == markerBeforeRestart.byteCount)
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func persistenceFingerprint(_ bytes: Data?) -> String {
        var material = Data([bytes == nil ? 0 : 1])
        if let bytes { material.append(bytes) }
        return DeviceIdentity.hostID(ofStaticKey: material)
    }

    private func clearLegacyDefaults(_ defaults: UserDefaults) {
        for key in [
            HydrangeaSessionMirrorStore.defaultsKey,
            CredentialTombstoneStore.defaultsKey,
            HydrangeaNodeSettings.storageModeKey,
            HydrangeaNodeSettings.diskCapGiBKey,
            HydrangeaNodeSettings.snapshotSecondsKey,
            HydrangeaNodeSettings.relayAllowedKey,
            HydrangeaNodeSettings.paranoidModeKey,
        ] {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }

}
