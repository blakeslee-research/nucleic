import Foundation
import Testing
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode

@testable import NucleicCore

@Suite("Hydrangea legacy persistence adapter", .serialized)
struct HydrangeaLegacyPersistenceAdapterTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func liveConstructionUsesStandardDefaultsAndExplicitDomain() throws {
        let database = try GRDBMetadataStore(path: nil)
        let adapter = HydrangeaLegacyPersistenceAdapter.live(
            database: database,
            pairedDevicesURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("unused-paired-devices.json"),
            persistentDomainName: "xyz.blakeslee.nucleic")

        #expect(adapter.verifyingDefaults.defaults === UserDefaults.standard)
        #expect(adapter.verifyingDefaults.persistentDomainName == "xyz.blakeslee.nucleic")
    }

    @Test func defaultsRowsUseOneInjectedInstanceAndStrictRawDomain() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let mirror = HydrangeaSessionMirror(
            sessionID: SessionID(rawValue: "session-z"),
            originProjectID: ProjectID(rawValue: "project-a"), hostID: "host-1",
            summary: nil, updatedAt: now)
        let stone = CredentialTombstone(
            kind: .codexAuth, deletedAt: now, originDeviceID: "device-a")
        let settings = try HydrangeaLegacySettingsDocument(
            storageMode: .all, diskCapGiB: 16, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true)

        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([mirror]), for: .sessionMirror)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([stone]), for: .credentialTombstones)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode(settings), for: .settings)

        let mirrorBytes = try #require(await fixture.adapter.readDocument(for: .sessionMirror))
        #expect(try JSONDecoder().decode([HydrangeaSessionMirror].self, from: mirrorBytes)
            == [mirror])
        let stoneBytes = try #require(
            await fixture.adapter.readDocument(for: .credentialTombstones))
        #expect(try JSONDecoder().decode([CredentialTombstone].self, from: stoneBytes)
            == [stone])
        let settingsBytes = try #require(await fixture.adapter.readDocument(for: .settings))
        let decodedSettings = try JSONDecoder().decode(
            HydrangeaLegacySettingsDocument.self, from: settingsBytes)
        #expect(decodedSettings == settings)
        #expect(try decodedSettings.resolvedSnapshot(revision: 9) == HydrangeaSettingsSnapshot(
            storageMode: .all, diskCapGiB: 16, snapshotSeconds: 45,
            relayAllowed: false, paranoidMode: true, revision: 9))

        fixture.defaults.set("wrong-type", forKey: HydrangeaNodeSettings.diskCapGiBKey)
        await #expect(throws: HydrangeaVerifyingUserDefaultsError.typeMismatch(
            key: HydrangeaNodeSettings.diskCapGiBKey, expected: "Int")) {
            _ = try await fixture.adapter.readDocument(for: .settings)
        }
    }

    @Test func pairedDevicesAcceptLegacyArrayAndRejectUnwritableMedium() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let device = PairedDevice(
            deviceID: "device-b", label: "Phone", staticPublicKey: Data([1, 2, 3]),
            pairedAt: now)
        let legacyArray = try JSONEncoder().encode([device])

        try await fixture.adapter.replaceDocument(legacyArray, for: .pairedDevices)
        let canonical = try #require(await fixture.adapter.readDocument(for: .pairedDevices))
        let raw = try JSONSerialization.jsonObject(with: canonical) as? [String: Any]
        #expect((raw?["devices"] as? [[String: Any]])?.count == 1)
        #expect((raw?["tombstones"] as? [[String: Any]])?.isEmpty == true)

        let blocker = fixture.root.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blocker)
        let unwritable = HydrangeaLegacyPersistenceAdapter(
            database: fixture.database,
            verifyingDefaults: fixture.adapter.verifyingDefaults,
            pairedDevicesURL: blocker.appendingPathComponent("paired-devices.json"))
        await #expect(throws: (any Error).self) {
            try await unwritable.replaceDocument(legacyArray, for: .pairedDevices)
        }
        #expect(!FileManager.default.fileExists(
            atPath: blocker.appendingPathComponent("paired-devices.json").path))
    }

    @Test func originAndDispatchRowsAreCanonicalAndStrict() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-a"), name: "Demo", rootPath: "/repo",
            defaultBranch: "main", createdAt: now)
        let session = Session(
            id: SessionID(rawValue: "session-a"), projectID: project.id,
            backend: .claudeCode, title: "Legacy", transcriptPath: "/tmp/a.jsonl",
            createdAt: now, updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(session)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue, originDeviceID: "device-old"))

        let attributionBytes = try #require(
            await fixture.adapter.readDocument(for: .sessionAttribution))
        var attributions = try JSONDecoder().decode(
            [HydrangeaLegacySessionAttribution].self, from: attributionBytes)
        #expect(attributions == [HydrangeaLegacySessionAttribution(
            sessionID: session.id.rawValue, originDeviceID: "device-old")])
        attributions = [HydrangeaLegacySessionAttribution(
            sessionID: session.id.rawValue, originDeviceID: "device-new")]
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode(attributions), for: .sessionAttribution)
        #expect(try await fixture.database.hydrangeaSessionAttributions() == attributions)

        let dispatch = MeshDispatchRecord(
            id: "dispatch-a", projectID: project.id, message: "Run it", model: nil,
            effort: nil, auto: nil, createdAt: now)
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([dispatch]), for: .meshDispatch)
        #expect(try await fixture.database.queuedMeshDispatches() == [dispatch])
        let duplicate = try JSONEncoder().encode([dispatch, dispatch])
        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.duplicateRecord(
            .meshDispatch, dispatch.id)) {
            try await fixture.adapter.replaceDocument(duplicate, for: .meshDispatch)
        }
    }

    @Test func attributionReconcileAdoptsOnlySessionsMissingFromTheDocument() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-adopt"), name: "Adopt", rootPath: "/adopt",
            defaultBranch: "main", createdAt: now)
        let known = Session(
            id: SessionID(rawValue: "session-known"), projectID: project.id,
            backend: .claudeCode, title: "Known", transcriptPath: "/tmp/known.jsonl",
            createdAt: now, updatedAt: now)
        let extra = Session(
            id: SessionID(rawValue: "session-extra"), projectID: project.id,
            backend: .claudeCode, title: "Extra", transcriptPath: "/tmp/extra.jsonl",
            createdAt: now, updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(known)
        try await fixture.database.saveSession(extra)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: known.id.rawValue, originDeviceID: "known-old"))
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: extra.id.rawValue, originDeviceID: "extra-existing"))

        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                sessionID: known.id.rawValue, originDeviceID: "known-desired")]),
            for: .sessionAttribution)

        let rows = try await fixture.database.hydrangeaSessionAttributions()
        #expect(rows.first { $0.sessionID == known.id.rawValue }?.originDeviceID
            == "known-desired")
        #expect(rows.first { $0.sessionID == extra.id.rawValue }?.originDeviceID
            == "extra-existing")
    }

    @Test func attributionReconcileDropsDocumentSessionsMissingFromTheDatabase() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-reject"), name: "Reject", rootPath: "/reject",
            defaultBranch: "main", createdAt: now)
        let existing = Session(
            id: SessionID(rawValue: "session-existing"), projectID: project.id,
            backend: .claudeCode, title: "Existing", transcriptPath: "/tmp/existing.jsonl",
            createdAt: now, updatedAt: now)
        let original = HydrangeaLegacySessionAttribution(
            sessionID: existing.id.rawValue, originDeviceID: "existing-origin")
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(existing)
        try await fixture.database.upsertHydrangeaSessionAttribution(original)
        let desired = [
            HydrangeaLegacySessionAttribution(
                sessionID: existing.id.rawValue, originDeviceID: "changed-origin"),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-missing", originDeviceID: "missing-origin"),
        ]

        // The deleted session's row is dropped instead of failing the whole gate; the live
        // session's row is still written.
        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode(desired), for: .sessionAttribution)
        #expect(try await fixture.database.hydrangeaSessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: existing.id.rawValue, originDeviceID: "changed-origin"),
        ])
    }

    @Test func attributionReconcileOfOnlyDeletedSessionsKeepsLiveRowsUntouched() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-gone"), name: "Gone", rootPath: "/gone",
            defaultBranch: "main", createdAt: now)
        let live = Session(
            id: SessionID(rawValue: "session-live"), projectID: project.id,
            backend: .claudeCode, title: "Live", transcriptPath: "/tmp/live.jsonl",
            createdAt: now, updatedAt: now)
        let original = HydrangeaLegacySessionAttribution(
            sessionID: live.id.rawValue, originDeviceID: "live-origin")
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(live)
        try await fixture.database.upsertHydrangeaSessionAttribution(original)

        try await fixture.adapter.replaceDocument(
            try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                sessionID: "session-deleted", originDeviceID: "deleted-origin")]),
            for: .sessionAttribution)

        #expect(try await fixture.database.hydrangeaSessionAttributions() == [original])
    }

    @Test func attributionReconcileStillRejectsDuplicateDocumentRows() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let row = HydrangeaLegacySessionAttribution(
            sessionID: "session-dup", originDeviceID: "origin")

        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.duplicateRecord(
            .sessionAttribution, "session-dup")) {
            try await fixture.adapter.replaceDocument(
                try JSONEncoder().encode([row, row]), for: .sessionAttribution)
        }
    }

    @Test func secretSourcesCannotEnterTheDocumentAdapter() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        await #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.hostIdentity)) {
            _ = try await fixture.adapter.readDocument(for: .hostIdentity)
        }
        await #expect(throws: HydrangeaPersistenceError.secretJournalForbidden(.relayCredential)) {
            try await fixture.adapter.replaceDocument(Data("secret".utf8), for: .relayCredential)
        }
    }

    /// Parks the adapter between its attribution writes and its read-back, the window a session
    /// delete can land in; `arrived()` returns once the adapter is parked, `release()` lets it go.
    ///
    /// `arrived()` carries its own deadline: a `.timeLimit` cancellation does not resume a checked
    /// continuation, so an independent timer records an issue, releases the gate and resumes the
    /// wait. A released gate no longer parks, so the adapter finishes and the test fails instead of
    /// hanging.
    private actor ReadBackGate {
        private var parked: CheckedContinuation<Void, Never>?
        private var arrival: CheckedContinuation<Void, Never>?
        private var hasArrived = false
        private var released = false

        func park() async {
            hasArrived = true
            arrival?.resume()
            arrival = nil
            guard !released else { return }
            await withCheckedContinuation { parked = $0 }
        }

        func arrived(
            timeout: Duration = hydrangeaFixtureWaitTimeout,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            if hasArrived { return }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self.expireArrival(after: timeout, sourceLocation: sourceLocation)
            }
            defer { timer.cancel() }
            await withCheckedContinuation { arrival = $0 }
        }

        private func expireArrival(after timeout: Duration, sourceLocation: SourceLocation) {
            guard !hasArrived else { return }
            Issue.record(
                "the adapter did not reach the read-back window within \(timeout); releasing the gate",
                sourceLocation: sourceLocation)
            release()
            arrival?.resume()
            arrival = nil
        }

        func release() {
            released = true
            parked?.resume()
            parked = nil
        }
    }

    /// Join `task`, but never hang on it: an independent timer records an issue, releases the
    /// held gate and cancels the task, so the test fails instead of stalling the suite.
    private func joinBounded<Success: Sendable, Failure: Error>(
        _ task: Task<Success, Failure>, _ what: String, releasing gate: ReadBackGate,
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Result<Success, Failure> {
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            Issue.record(
                "\(what) did not finish within \(timeout); releasing the held gate",
                sourceLocation: sourceLocation)
            await gate.release()
            task.cancel()
        }
        defer { timer.cancel() }
        return await task.result
    }

    private func attributionSession(_ name: String, in project: Project) -> Session {
        Session(
            id: SessionID(rawValue: "session-\(name)"), projectID: project.id,
            backend: .claudeCode, title: name, transcriptPath: "/tmp/\(name).jsonl",
            createdAt: now, updatedAt: now)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAdoptedSessionDeletedBetweenSnapshotAndReadBackDoesNotFailTheGate() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-race"), name: "Race", rootPath: "/race",
            defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let adopted = attributionSession("adopted", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)
        try await fixture.database.saveSession(adopted)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: adopted.id.rawValue, originDeviceID: "adopted-origin"))

        // The document names only `kept`; `adopted` is snapshotted as a row the database holds
        // beyond the document, so the adapter expects to read it back unchanged.
        let gate = ReadBackGate()
        await fixture.adapter.setAttributionBeforeReadBackForTesting { await gate.park() }
        let adapter = fixture.adapter
        let keptSessionID = kept.id.rawValue
        let reconcile = Task { [adapter, keptSessionID] in
            try await adapter.replaceDocument(
                try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                    sessionID: keptSessionID, originDeviceID: "kept-origin")]),
                for: .sessionAttribution)
        }
        await gate.arrived()
        try await fixture.database.deleteSession(id: adopted.id)
        await gate.release()

        try await joinBounded(reconcile, "the reconciliation", releasing: gate).get()
        #expect(try await fixture.database.hydrangeaSessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: kept.id.rawValue, originDeviceID: "kept-origin"),
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDocumentSessionDeletedBetweenSnapshotAndReadBackDoesNotFailTheGate() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-race-doc"), name: "RaceDoc", rootPath: "/race-doc",
            defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let doomed = attributionSession("doomed", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)
        try await fixture.database.saveSession(doomed)

        let gate = ReadBackGate()
        await fixture.adapter.setAttributionBeforeReadBackForTesting { await gate.park() }
        let adapter = fixture.adapter
        let keptSessionID = kept.id.rawValue
        let doomedSessionID = doomed.id.rawValue
        let reconcile = Task { [adapter, keptSessionID, doomedSessionID] in
            try await adapter.replaceDocument(
                try JSONEncoder().encode([
                    HydrangeaLegacySessionAttribution(
                        sessionID: keptSessionID, originDeviceID: "kept-origin"),
                    HydrangeaLegacySessionAttribution(
                        sessionID: doomedSessionID, originDeviceID: "doomed-origin"),
                ]),
                for: .sessionAttribution)
        }
        await gate.arrived()
        try await fixture.database.deleteSession(id: doomed.id)
        await gate.release()

        try await joinBounded(reconcile, "the reconciliation", releasing: gate).get()
        #expect(try await fixture.database.hydrangeaSessionAttributions() == [
            HydrangeaLegacySessionAttribution(
                sessionID: kept.id.rawValue, originDeviceID: "kept-origin"),
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDeletionDuringReadBackDoesNotMaskARealMismatch() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-race-real"), name: "RaceReal", rootPath: "/race-real",
            defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let doomed = attributionSession("doomed", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)
        try await fixture.database.saveSession(doomed)

        // Alongside the deletion, a surviving row is changed behind the adapter's back: that
        // difference is not a deletion and must still fail the read-back.
        let database = fixture.database
        let doomedID = doomed.id
        let keptID = kept.id.rawValue
        await fixture.adapter.setAttributionBeforeReadBackForTesting {
            try? await database.deleteSession(id: doomedID)
            try? await database.upsertHydrangeaSessionAttribution(
                HydrangeaLegacySessionAttribution(
                    sessionID: keptID, originDeviceID: "tampered"))
        }

        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.readBackMismatch(
            .sessionAttribution)) {
            try await fixture.adapter.replaceDocument(
                try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                    sessionID: keptID, originDeviceID: "kept-origin")]),
                for: .sessionAttribution)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anInsertionInsideTheReadBackWindowIsStillARealMismatch() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-insert-unserialized"), name: "Insert",
            rootPath: "/insert", defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let born = attributionSession("born", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)

        // The tolerance is deletion-only: a session born in the window, outside the lane that
        // serializes insertions, is a row the snapshot never expected and must fail the gate.
        let database = fixture.database
        await fixture.adapter.setAttributionBeforeReadBackForTesting {
            try? await database.saveSession(born)
            try? await database.upsertHydrangeaSessionAttribution(
                HydrangeaLegacySessionAttribution(
                    sessionID: born.id.rawValue, originDeviceID: "born-origin"))
        }

        await #expect(throws: HydrangeaLegacyPersistenceAdapterError.readBackMismatch(
            .sessionAttribution)) {
            try await fixture.adapter.replaceDocument(
                try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
                    sessionID: kept.id.rawValue, originDeviceID: "kept-origin")]),
                for: .sessionAttribution)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSessionCreatedDuringReconciliationDoesNotFailTheGateWhenInsertionIsSerialized() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let project = Project(
            id: ProjectID(rawValue: "project-insert-serialized"), name: "Insert",
            rootPath: "/insert-serialized", defaultBranch: "main", createdAt: now)
        let kept = attributionSession("kept", in: project)
        let born = attributionSession("born", in: project)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(kept)

        let gate = ReadBackGate()
        await fixture.adapter.setAttributionBeforeReadBackForTesting { await gate.park() }
        let document = try JSONEncoder().encode([HydrangeaLegacySessionAttribution(
            sessionID: kept.id.rawValue, originDeviceID: "kept-origin")])
        let adapter = fixture.adapter
        let reconcile = Task { [adapter, document] in
            try await adapter.replaceDocument(document, for: .sessionAttribution)
        }
        await gate.arrived()

        // `AppStore.createSession` runs the row insert and its attribution as one body on the
        // session-attribution lane, so it waits for the reconciliation that holds the lane.
        let database = fixture.database
        let creation = Task {
            _ = try await self.joinBounded(reconcile, "the reconciliation", releasing: gate).get()
            try await database.saveSession(born)
            try await database.upsertHydrangeaSessionAttribution(
                HydrangeaLegacySessionAttribution(
                    sessionID: born.id.rawValue, originDeviceID: "born-origin"))
        }
        // Held in the read-back window, the new chat's row does not exist yet.
        #expect(try await fixture.database.loadSession(id: born.id) == nil)
        await gate.release()

        try await joinBounded(reconcile, "the reconciliation", releasing: gate).get()
        try await joinBounded(creation, "the session creation", releasing: gate).get()
        #expect(try await fixture.database.hydrangeaSessionAttributions().map(\.sessionID).sorted()
            == [born.id.rawValue, kept.id.rawValue].sorted())

        // The next reconciliation adopts the new chat's row and verifies cleanly.
        await fixture.adapter.setAttributionBeforeReadBackForTesting(nil)
        try await fixture.adapter.replaceDocument(document, for: .sessionAttribution)
        #expect(try await fixture.database.hydrangeaSessionAttributions().map(\.sessionID).sorted()
            == [born.id.rawValue, kept.id.rawValue].sorted())
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-legacy-adapter-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "hydrangea-legacy-adapter-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("keep-domain", forKey: "fixture-sentinel")
        let database = try GRDBMetadataStore(path: nil)
        let adapter = HydrangeaLegacyPersistenceAdapter(
            database: database,
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, persistentDomainName: suite),
            pairedDevicesURL: root.appendingPathComponent("paired-devices.json"))
        return Fixture(
            root: root, suite: suite, defaults: defaults,
            database: database, adapter: adapter)
    }

    private struct Fixture {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        let database: GRDBMetadataStore
        let adapter: HydrangeaLegacyPersistenceAdapter

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
