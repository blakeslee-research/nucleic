import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode
@testable import NucleicCore

/// §5/§6 as the app sees them: which destination a materialization resolves to, what the
/// acquisition journal records before anything mutates, what boot recovery does with a row that
/// died mid-flight, and what a dispatched start's durable receipt says at every exit.
///
/// The fixture's store has no durability port, so every materialization stops at the engine
/// boundary. That is deliberate: the repository half is proved end to end in
/// `NucleicHydrangeaTests`, and stopping here is what makes the *decisions* — identity, staging,
/// receipt, cleanup — observable without a live mesh.
@MainActor
@Suite(
    "AppStore Hydrangea project materialization", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreProjectMaterializationTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let tipA = String(repeating: "a", count: 40)
    private static let tipB = String(repeating: "b", count: 40)
    private static let treeA = String(repeating: "c", count: 40)
    private static let treeB = String(repeating: "d", count: 40)

    // MARK: - Builders

    private func makePin(
        projectUUID: UUID, writer: String = "origin-host", branch: String = "main",
        tip: String = tipA
    ) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .history, writerDeviceID: writer,
                manifestID: "manifest-history", ownerGeneration: 1, snapshotSeq: 7,
                keyGeneration: nil),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .worktreeSnapshot, writerDeviceID: writer,
                manifestID: "manifest-root", ownerGeneration: 1, snapshotSeq: 9,
                keyGeneration: nil),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/\(branch)", tipSHA: tip)],
            headBranch: branch, headTipSHA: tip)
    }

    private func makeSource(
        pin: HydrangeaMaterializationPin, originProjectID: ProjectID, name: String = "Origin",
        rootCommitSHA: String? = nil, normalizedRemote: String? = nil,
        defaultBranch: String = "main", requestID: String = "acq-1",
        fallbackCloneURL: String? = nil
    ) -> WireHydrangeaMaterializeSource {
        WireHydrangeaMaterializeSource(
            project: ProjectDescriptor(
                projectID: originProjectID, name: name, rootCommitSHA: rootCommitSHA,
                normalizedRemote: normalizedRemote, defaultBranch: defaultBranch,
                cloneURL: fallbackCloneURL),
            pin: pin, fallbackCloneURL: fallbackCloneURL, acquisitionRequestID: requestID,
            sourceCandidates: ["origin-host"])
    }

    /// The exact wire text a transiently refused start carries, spelled through the protocol
    /// constant rather than as a literal. The dispatching node decides whether to re-attempt an
    /// intent ID by testing that one prefix, so a test carrying its own copy of the string would go
    /// on agreeing with itself long after the two sides had stopped agreeing with each other.
    private func transient(_ message: String) -> String {
        HydrangeaDispatchRefusalClass.transientPrefix + message
    }

    private func digest(
        _ source: WireHydrangeaMaterializeSource, from sourceDeviceID: String
    ) -> String {
        HydrangeaMaterializationNaming.acquisitionRequestDigest(
            sourceDeviceID: sourceDeviceID, originProjectID: source.project.projectID,
            projectUUID: source.pin.projectUUID, rootCommitSHA: source.project.rootCommitSHA,
            normalizedRemote: source.project.normalizedRemote,
            defaultBranch: source.project.defaultBranch, pin: source.pin,
            acquisition: .materialized)
    }

    /// The error a materialization answered with, or nil when it unexpectedly succeeded.
    private func materializationError(
        _ store: AppStore, _ source: WireHydrangeaMaterializeSource, from sourceDeviceID: String
    ) async -> WireError? {
        do {
            _ = try await store.materializeHydrangeaProject(
                source, from: sourceDeviceID,
                lease: HydrangeaProjectMaterializationLease())
            return nil
        } catch let error as WireError {
            return error
        } catch {
            Issue.record("unexpected error type: \(error)")
            return nil
        }
    }

    private func seedProject(
        _ fixture: AppStoreHydrangeaFixture, id: String, name: String, rootPath: String
    ) async throws -> Project {
        let project = Project(
            id: ProjectID(rawValue: id), name: name, rootPath: rootPath,
            defaultBranch: "main", createdAt: now)
        try await fixture.database.saveProject(project)
        await fixture.store.loadProjects()
        pinSenders(fixture)
        return project
    }

    /// The devices these tests send from, pinned as member Macs: a sender-attributed start or
    /// materialization only ever arrives on a pinned connection, and the store refuses a sender it
    /// has no pin for (tenancy plan §7.1, the sender rule). Appended, so a test's own pins stay.
    private func pinSenders(_ fixture: AppStoreHydrangeaFixture) {
        for deviceID in ["origin-host", "other-host"]
        where !fixture.store.pairedDevices.contains(where: { $0.deviceID == deviceID }) {
            fixture.store.pairedDevices.append(PairedDevice(
                deviceID: deviceID, label: deviceID, staticPublicKey: Data(),
                pairedAt: now, lastSeenAt: now, kind: .mac))
        }
    }

    // MARK: - §5.3 destination

    @Test("a namespace binding adopts its project before any identity guess")
    func aNamespaceBindingAdoptsItsProjectBeforeAnyIdentityGuess() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let uuid = UUID()
        let project = try await seedProject(
            fixture, id: "bound-local", name: "Bound", rootPath: fixture.repo.root)
        let pin = makePin(projectUUID: uuid)
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: uuid,
                sourceDeviceID: pin.sourceDeviceID, createdAt: now))
        // Deliberately unrelated identity facts: the binding, not the fingerprint, is the reason
        // this adopts — and an identity match would have picked the same row for the wrong reason.
        let source = makeSource(
            pin: pin, originProjectID: ProjectID(rawValue: "origin-side"),
            rootCommitSHA: String(repeating: "9", count: 40),
            normalizedRemote: "example.com/unrelated")

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message == "This host has no durable Hydrangea runtime.")

        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1"))
        #expect(row.stagingPath == project.rootPath)
        #expect(row.localProjectID == project.id)
        #expect(row.phase == .failed)
        // The adopt decision is journaled, not re-derived: this row's "staging path" is the
        // adopted project's own repository, and a recovery reading the phase ladder alone cannot
        // tell that apart from abandoned scratch space.
        #expect(row.adoptedExistingProject)
        // An adopted destination is never cleaned up: the path is that project's repository.
        #expect(FileManager.default.fileExists(atPath: project.rootPath))
    }

    @Test("a strict repository identity match adopts that project")
    func aStrictRepositoryIdentityMatchAdoptsThatProject() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "identity-local", name: "Identity", rootPath: fixture.repo.root)
        let rootCommit = try await fixture.repo.revParse("HEAD")
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), rootCommitSHA: rootCommit)

        _ = await materializationError(fixture.store, source, from: "origin-host")

        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1"))
        #expect(row.stagingPath == project.rootPath)
        #expect(row.localProjectID == project.id)
    }

    @Test("two local rows matching the same repository is a conflict, not a pick")
    func twoLocalRowsMatchingTheSameRepositoryIsAConflict() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        _ = try await seedProject(
            fixture, id: "twin-one", name: "One", rootPath: fixture.repo.root)
        _ = try await seedProject(
            fixture, id: "twin-two", name: "Two", rootPath: fixture.repo.root)
        let rootCommit = try await fixture.repo.revParse("HEAD")
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), rootCommitSHA: rootCommit)

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message == "More than one project on this host matches that repository.")

        // The conflict is decided before the journal is written, so a retry after the operator
        // resolves the ambiguity is not stuck behind a stored terminal row.
        let row = try await fixture.database.hydrangeaAcquisition(
            sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1")
        #expect(row == nil)
    }

    @Test("one agreeing identity fact never outvotes a contradicting one, in either direction")
    func aContradictedIdentityIsRefusedInEitherDirection() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "contradicted-local", name: "Contradicted", rootPath: fixture.repo.root)
        let localRoot = String(repeating: "1", count: 40)
        let otherRoot = String(repeating: "2", count: 40)
        // Seeded after `seedProject`, whose reload filters this cache to live projects. Both facts
        // have to be published on both sides for a disagreement to be expressible at all.
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: localRoot,
            normalizedRemote: "example.com/shared", defaultBranch: "main")

        // Same remote, different root commit. An OR over positive facts adopts here — and installs
        // this origin's refs into a repository it has just been told is a different one.
        let remoteAgrees = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), rootCommitSHA: otherRoot,
            normalizedRemote: "example.com/shared", requestID: "acq-root-differs")
        let first = await materializationError(fixture.store, remoteAgrees, from: "origin-host")
        #expect(
            first?.message == "That project's identity conflicts with one already on this host.")

        // The mirror image: the root commit agrees and the remote names something else.
        let rootAgrees = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), rootCommitSHA: localRoot,
            normalizedRemote: "example.com/elsewhere", requestID: "acq-remote-differs")
        let second = await materializationError(fixture.store, rootAgrees, from: "origin-host")
        #expect(
            second?.message == "That project's identity conflicts with one already on this host.")

        // A conflict is a fact about local state, not about the request, so neither refusal wrote
        // a journal row: the same ID is replayable once whichever side misdescribes itself is
        // corrected, and nothing on disk was touched on the way to deciding it.
        for requestID in ["acq-root-differs", "acq-remote-differs"] {
            let row = try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: requestID)
            #expect(row == nil)
        }
        #expect(fixture.store.projects.map(\.id) == [project.id])

        // The control: both published facts agree, and the same rung adopts that project.
        let agreeing = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), rootCommitSHA: localRoot,
            normalizedRemote: "example.com/shared", requestID: "acq-agrees")
        _ = await materializationError(fixture.store, agreeing, from: "origin-host")
        let adopted = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-agrees"))
        #expect(adopted.localProjectID == project.id)
        #expect(adopted.adoptedExistingProject)
    }

    @Test("a fully described but unrelated local project is not an identity conflict")
    func anUnrelatedLocalProjectDoesNotRefuseMaterialization() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "unrelated-local", name: "Unrelated", rootPath: fixture.repo.root)
        // Both facts published on both sides, and both disagree: a different repository, which is
        // the ordinary state of any Mac that holds more than one project. Until 2026-10-02 this
        // refused every materialization with "conflicts with one already on this host".
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name,
            rootCommitSHA: String(repeating: "1", count: 40),
            normalizedRemote: "example.com/local", defaultBranch: "main")
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"),
            rootCommitSHA: String(repeating: "2", count: 40),
            normalizedRemote: "example.com/elsewhere", requestID: "acq-unrelated")

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message != "That project's identity conflicts with one already on this host.")
        // It got as far as staging a fresh destination — past identity, into the journal — and
        // the unrelated project was neither adopted nor touched.
        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-unrelated"))
        #expect(row.localProjectID == nil)
        #expect(!row.adoptedExistingProject)
        #expect(fixture.store.projects.map(\.id) == [project.id])
    }

    @Test("an unmatched project stages under the control base and is cleaned up on failure")
    func anUnmatchedProjectStagesUnderTheControlBaseAndIsCleanedUp() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        _ = try await seedProject(
            fixture, id: "unrelated", name: "Unrelated", rootPath: fixture.repo.root)
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), requestID: "acq-fresh")

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message == "This host has no durable Hydrangea runtime.")

        let expectedStaging = (ProjectCloner.controlBase as NSString).appendingPathComponent(
            HydrangeaMaterializationNaming.stagingDirectoryName(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-fresh"))
        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-fresh"))
        #expect(row.stagingPath == expectedStaging)
        #expect(row.localProjectID == nil)
        #expect(row.finalPath == nil)
        #expect(row.phase == .failed)
        #expect(!FileManager.default.fileExists(atPath: expectedStaging))
        // Nothing was registered, so the project list is exactly what it was.
        #expect(fixture.store.projects.map(\.id) == [ProjectID(rawValue: "unrelated")])
    }

    @Test("an origin project ID that is already taken locally does not cause adoption")
    func aTakenOriginProjectIDDoesNotCauseAdoption() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let local = try await seedProject(
            fixture, id: "shared-id", name: "Local", rootPath: fixture.repo.root)
        // The origin calls its project by the same ID this host already uses for an unrelated
        // repository. "The origin calls it X" is not evidence that this host's X is that repo.
        let source = makeSource(pin: makePin(projectUUID: UUID()), originProjectID: local.id)

        _ = await materializationError(fixture.store, source, from: "origin-host")

        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1"))
        #expect(row.stagingPath != local.rootPath)
        #expect(row.originProjectID == local.id)
        #expect(row.localProjectID == nil)
    }

    // MARK: - §5.1 create seam

    @Test("a materialization whose pin names another origin device is refused at the seam")
    func aMaterializationClaimingAnotherOriginIsRefusedAtTheSeam() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        pinSenders(fixture)
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), requestID: "acq-seam")
        let request = WireCreateProjectRequest(
            gitURL: "", requestID: "acq-seam", materialize: source)

        // The pin says "origin-host"; the connection says "other-host". A pin is payload, and
        // everything this request would write down — the namespace binding, the fetch candidates,
        // the applied-pin marker — names a device. Honoring the payload would let any paired peer
        // bind this host's namespace to a device that never sent anything.
        var refused: WireError?
        do {
            _ = try await fixture.store.materializeProject(request, from: "other-host")
        } catch let error as WireError {
            refused = error
        }
        #expect(refused?.code == .unauthorized)
        #expect(refused?.message == "That dispatch claims an origin device it isn't sending from.")
        // Refused before the journal, under either key: a spoof must not consume the real origin's
        // acquisition ID, and it must not reserve a row under the sender's own name either.
        for device in ["other-host", "origin-host"] {
            let row = try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: device, acquisitionRequestID: "acq-seam")
            #expect(row == nil)
        }

        // The same bytes from the device the pin actually names reach the live admission gate.
        // This fixture has no runtime, so it is transiently refused without consuming the journal
        // key — the same path quarantine uses while its cleanup obligation is outstanding.
        var accepted: WireError?
        do {
            _ = try await fixture.store.materializeProject(request, from: "origin-host")
        } catch let error as WireError {
            accepted = error
        }
        #expect(accepted?.message == transient(
            "This host is temporarily unavailable for project materialization."))
        let row = try await fixture.database.hydrangeaAcquisition(
            sourceDeviceID: "origin-host", acquisitionRequestID: "acq-seam")
        #expect(row == nil)
    }

    @Test("project-key lifecycle ownership invalidates landing and distribution epochs")
    func projectKeyLifecycleOwnershipInvalidatesBothEpochs() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let landing = try #require(fixture.store.captureProjectKeyLandingAdmission())
        let distribution = fixture.store.captureProjectKeyDistributionEpoch()
        #expect(fixture.store.projectKeyLandingAdmissionIsCurrent(landing))
        #expect(fixture.store.projectKeyDistributionIsCurrent(distribution))

        let owner = fixture.store.beginProjectKeyLifecycleTransaction()
        #expect(fixture.store.captureProjectKeyLandingAdmission() == nil)
        #expect(!fixture.store.projectKeyLandingAdmissionIsCurrent(landing))
        #expect(!fixture.store.projectKeyDistributionIsCurrent(distribution))
        #expect(fixture.store.beginProjectMaterializationLease()?.id == nil)

        await fixture.store.finishProjectKeyLifecycleTransactionAndRecompute(owner)
        let nextLanding = try #require(fixture.store.captureProjectKeyLandingAdmission())
        let nextDistribution = fixture.store.captureProjectKeyDistributionEpoch()
        #expect(fixture.store.projectKeyLandingAdmissionIsCurrent(nextLanding))
        #expect(fixture.store.projectKeyDistributionIsCurrent(nextDistribution))
        #expect(!fixture.store.projectKeyDistributionIsCurrent(distribution))
    }

    @Test("landing stays closed after the lifecycle owner releases while v49 is pending")
    func landingAdmissionIncludesTheDurableCleanupObligation() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let owner = fixture.store.beginProjectKeyLifecycleTransaction("admission-test")
        #expect(await fixture.store.quarantineProjectKeysAfterPurgeFailure(
            NSError(domain: "test", code: 1), context: "test quarantine"))

        await fixture.store.finishProjectKeyLifecycleTransactionAndRecompute(owner)

        #expect(try await fixture.database.projectKeyMaterialCleanupPending())
        #expect(fixture.store.captureProjectKeyLandingAdmission() == nil)
        #expect(fixture.store.currentProjectKeyLandingRefusalReason() == "quarantine-active")
    }

    @Test("Mac leave invalidates and drains an admitted materialization before removing its peer")
    func macLeaveDrainsMaterializationBeforePairingRemoval() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let peerID = "paired-mac"
        fixture.store.pairedDevices = [PairedDevice(
            deviceID: peerID, label: "Paired Mac", staticPublicKey: Data(),
            pairedAt: now, lastSeenAt: now, kind: .mac)]
        let mirrored = try await fixture.seedRemoteArtifacts(deviceID: peerID)

        // A cockpit Mac has no runner vault, but it is still a materialization receiver. Give the
        // admission predicate the same live projections a running node reports, then hold one
        // admitted lease across leave's first suspension.
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let custodyRoot = URL(fileURLWithPath: fixture.repo.container, isDirectory: true)
            .appendingPathComponent("mac-leave-custody", isDirectory: true)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: custodyRoot, ownerDeviceID: { "mac-leave" })
        var factory = HydrangeaDurabilityRuntimeFactory { _, _, _ in service }
        factory.projectMutationFence = await node.projectMutationFence
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("mac-leave")
        let box = await node.durabilityRuntimeBox
        try await box.installIfNeeded(
            factory: factory, root: custodyRoot, escrow: .none, ownerDeviceID: owner)
        #expect(fixture.store.runnerCredentialVault == nil)
        fixture.store.syncRunning = true
        fixture.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        let lease = try #require(fixture.store.beginProjectMaterializationLease())

        let leaving = Task { @MainActor in await fixture.store.leaveMesh() }
        #expect(await hydrangeaEventually(timeout: .seconds(5)) {
            do {
                try lease.token.checkpoint()
                return false
            } catch {
                return true
            }
        })

        // The close is synchronous, while the roster/mirror side waits behind the lease drain.
        #expect(await fixture.hasMirror(sessionID: mirrored))
        #expect(try await fixture.hasCasts(deviceID: peerID))

        fixture.store.finishProjectMaterializationLease(lease)
        await leaving.value
        #expect(fixture.store.pairedDevices.isEmpty)
        #expect(await !fixture.hasMirror(sessionID: mirrored))
        #expect(!(try await fixture.hasCasts(deviceID: peerID)))
    }

    // MARK: - §5.2 journal

    @Test("reusing an acquisition ID for a different request is refused before any mutation")
    func reusingAnAcquisitionIDForADifferentRequestIsRefused() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let first = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"))
        _ = await materializationError(fixture.store, first, from: "origin-host")

        // Same key, a pin that names a different tip: a different request wearing an old name.
        let second = makeSource(
            pin: makePin(projectUUID: UUID(), tip: Self.tipB),
            originProjectID: ProjectID(rawValue: "origin-side"))
        let error = await materializationError(fixture.store, second, from: "origin-host")
        #expect(error?.message == "That acquisition ID was already used for a different request.")

        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1"))
        #expect(row.payloadDigest == digest(first, from: "origin-host"))
    }

    @Test("a stored failure is replayed rather than retried")
    func aStoredFailureIsReplayedRatherThanRetried() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"), requestID: "acq-stored")
        _ = try await fixture.database.reserveHydrangeaAcquisition(
            HydrangeaProjectAcquisitionRecord(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-stored",
                payloadDigest: digest(source, from: "origin-host"), phase: .staging,
                stagingPath: "/tmp/never-touched", originProjectID: source.project.projectID,
                sourceProjectUUID: source.pin.projectUUID, pin: source.pin,
                createdAt: now, updatedAt: now))
        _ = try await fixture.database.finishHydrangeaAcquisition(
            sourceDeviceID: "origin-host", acquisitionRequestID: "acq-stored", acquisition: nil,
            localProjectID: nil, finalPath: nil, terminalError: "The acquired content didn't verify on this host.",
            at: now)

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message == "The acquired content didn't verify on this host.")
        #expect(fixture.store.projects.isEmpty)
    }

    @Test("boot recovery abandons unpromoted staging and leaves promoted paths alone")
    func bootRecoveryAbandonsUnpromotedStagingAndKeepsPromotedPaths() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let pin = makePin(projectUUID: UUID())
        let abandoned = (fixture.repo.container as NSString)
            .appendingPathComponent("staging-abandoned")
        let promoted = (fixture.repo.container as NSString)
            .appendingPathComponent("staging-promoted")
        for path in [abandoned, promoted] {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        for (index, path) in [abandoned, promoted].enumerated() {
            _ = try await fixture.database.reserveHydrangeaAcquisition(
                HydrangeaProjectAcquisitionRecord(
                    sourceDeviceID: "origin-host", acquisitionRequestID: "acq-\(index)",
                    payloadDigest: "digest-\(index)", phase: .staging, stagingPath: path,
                    originProjectID: ProjectID(rawValue: "origin-side"),
                    sourceProjectUUID: pin.projectUUID, pin: pin, createdAt: now, updatedAt: now))
        }
        _ = try await fixture.database.advanceHydrangeaAcquisition(
            sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1", to: .renamed,
            stagingPath: nil, finalPath: promoted,
            localProjectID: ProjectID(rawValue: "promoted-local"), at: now)

        await fixture.store.recoverUnfinishedHydrangeaAcquisitions()

        #expect(!FileManager.default.fileExists(atPath: abandoned))
        #expect(FileManager.default.fileExists(atPath: promoted))
        for index in 0...1 {
            let row = try #require(
                try await fixture.database.hydrangeaAcquisition(
                    sourceDeviceID: "origin-host", acquisitionRequestID: "acq-\(index)"))
            #expect(row.phase == .failed)
            #expect(row.terminalError == "Interrupted by a restart before it was registered.")
        }
        #expect(try await fixture.database.unfinishedHydrangeaAcquisitions().isEmpty)
    }

    @Test("boot recovery never removes an adopted project's repository, whatever phase it died at")
    func bootRecoveryNeverRemovesAnAdoptedProjectRoot() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "adopt-local", name: "Adopted", rootPath: fixture.repo.root)
        let pin = makePin(projectUUID: UUID())
        // Every rung an adopt row can die on. `staging` is the one that matters most: adoption is
        // decided before the first phase advances, so a crash anywhere in the fetch leaves a row
        // sitting at `staging` whose recorded path is the user's own checkout.
        let phases: [HydrangeaAcquisitionJournalPhase] = [
            .staging, .objectsVerified, .destinationReserved, .renamed,
        ]
        for phase in phases {
            _ = try await fixture.database.reserveHydrangeaAcquisition(
                HydrangeaProjectAcquisitionRecord(
                    sourceDeviceID: "origin-host",
                    acquisitionRequestID: "adopt-\(phase.rawValue)",
                    payloadDigest: "digest-\(phase.rawValue)", phase: .staging,
                    stagingPath: project.rootPath, adoptedExistingProject: true,
                    localProjectID: project.id,
                    originProjectID: ProjectID(rawValue: "origin-side"),
                    sourceProjectUUID: pin.projectUUID, pin: pin, createdAt: now, updatedAt: now))
            guard phase != .staging else { continue }
            _ = try await fixture.database.advanceHydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "adopt-\(phase.rawValue)",
                to: phase, stagingPath: nil, finalPath: nil, localProjectID: nil, at: now)
        }
        // A fresh row alongside them: the guard narrows cleanup, it does not switch it off.
        let scratch = (fixture.repo.container as NSString).appendingPathComponent("scratch")
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        _ = try await fixture.database.reserveHydrangeaAcquisition(
            HydrangeaProjectAcquisitionRecord(
                sourceDeviceID: "origin-host", acquisitionRequestID: "fresh-row",
                payloadDigest: "digest-fresh", phase: .staging, stagingPath: scratch,
                originProjectID: ProjectID(rawValue: "origin-side"),
                sourceProjectUUID: pin.projectUUID, pin: pin, createdAt: now, updatedAt: now))

        await fixture.store.recoverUnfinishedHydrangeaAcquisitions()

        #expect(FileManager.default.fileExists(atPath: project.rootPath))
        #expect(!FileManager.default.fileExists(atPath: scratch))
        for phase in phases {
            let row = try #require(
                try await fixture.database.hydrangeaAcquisition(
                    sourceDeviceID: "origin-host",
                    acquisitionRequestID: "adopt-\(phase.rawValue)"))
            #expect(row.phase == .failed)
            // The decision survives the recovery that read it, so a second pass reads it too.
            #expect(row.adoptedExistingProject)
        }
        #expect(try await fixture.database.unfinishedHydrangeaAcquisitions().isEmpty)
    }

    @Test("a registered project's root is never cleaned up, whatever the journal row claims")
    func aRegisteredProjectRootIsNeverCleanedUp() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let live = try await seedProject(
            fixture, id: "live-local", name: "Live", rootPath: fixture.repo.root)
        let archivedRoot = (fixture.repo.container as NSString)
            .appendingPathComponent("archived-project")
        try FileManager.default.createDirectory(
            atPath: archivedRoot, withIntermediateDirectories: true)
        let archived = Project(
            id: ProjectID(rawValue: "archived-local"), name: "Archived", rootPath: archivedRoot,
            defaultBranch: "main", createdAt: now, archivedAt: now)
        try await fixture.database.saveProject(archived)
        await fixture.store.loadProjects()
        let pin = makePin(projectUUID: UUID())
        // Rows that do *not* carry the adopt flag — a row written before the flag existed, or one
        // corrupted since — and whose path is a project root anyway. The flag is the first guard;
        // this is the second, and it holds without believing anything the journal says.
        for (index, project) in [live, archived].enumerated() {
            _ = try await fixture.database.reserveHydrangeaAcquisition(
                HydrangeaProjectAcquisitionRecord(
                    sourceDeviceID: "origin-host", acquisitionRequestID: "unflagged-\(index)",
                    payloadDigest: "digest-unflagged-\(index)", phase: .staging,
                    stagingPath: project.rootPath, adoptedExistingProject: false,
                    originProjectID: ProjectID(rawValue: "origin-side"),
                    sourceProjectUUID: pin.projectUUID, pin: pin, createdAt: now, updatedAt: now))
        }

        await fixture.store.recoverUnfinishedHydrangeaAcquisitions()

        #expect(FileManager.default.fileExists(atPath: live.rootPath))
        // Archived is still registered: the row is kept precisely so the repository can be
        // unarchived, and "not in the sidebar" is not "free to delete".
        #expect(FileManager.default.fileExists(atPath: archivedRoot))
    }

    @Test("a published clone URL is never spent by the destination")
    func aFallbackCloneURLIsNeverSpentByTheDestination() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        // §5.8: a failed materialization is terminal on the destination. An older origin may
        // still publish a clone URL; it is decoded and ignored, and the origin re-places the chat.
        let source = makeSource(
            pin: makePin(projectUUID: UUID()),
            originProjectID: ProjectID(rawValue: "origin-side"),
            fallbackCloneURL: "https://example.com/origin.git")

        let error = await materializationError(fixture.store, source, from: "origin-host")
        #expect(error?.message == "This host has no durable Hydrangea runtime.")
        #expect(fixture.store.projects.isEmpty)
        let row = try #require(
            try await fixture.database.hydrangeaAcquisition(
                sourceDeviceID: "origin-host", acquisitionRequestID: "acq-1"))
        #expect(row.terminalAcquisition == nil)
    }

    @Test("key-sharing consent: a decline never outranks all-projects, and old rows decode")
    func projectKeySharingGrantSemantics() throws {
        let project = UUID()
        let other = UUID()
        var grant = ProjectKeySharingGrant(projects: [project])
        #expect(grant.allows(project))
        #expect(!grant.allows(other))

        grant = ProjectKeySharingGrant(allProjects: true, declinedProjects: [other])
        #expect(grant.allows(other))
        #expect(!grant.isEmpty)
        #expect(ProjectKeySharingGrant().isEmpty)

        let decoded = try JSONDecoder().decode(
            ProjectKeySharingGrant.self, from: Data(#"{"allProjects":true}"#.utf8))
        #expect(decoded == ProjectKeySharingGrant(allProjects: true))
    }

    @Test("delivered keys for another project are refused before anything is opened")
    func deliveredKeysForAnotherProjectAreRefused() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let pin = makePin(projectUUID: UUID())
        // Never opened: the shape check runs first, so the box's bytes are beside the point.
        let box = SealedCredentialBox(
            ephemeralPublicKey: Data(repeating: 9, count: 32),
            ciphertext: Data(repeating: 7, count: 64))
        func source(_ keys: [WireHydrangeaSealedProjectKey]) -> WireHydrangeaMaterializeSource {
            WireHydrangeaMaterializeSource(
                project: ProjectDescriptor(
                    projectID: ProjectID(rawValue: "origin-side"), name: "Origin",
                    rootCommitSHA: nil, normalizedRemote: nil, defaultBranch: "main"),
                pin: pin, acquisitionRequestID: "acq-1", sourceCandidates: ["origin-host"],
                sealedProjectKeys: keys)
        }

        // Nothing sealed is the ordinary case: the destination holds its own keys.
        #expect(await fixture.store.installDeliveredProjectKeys(
            source([]), from: "origin-host") == nil)
        // A box naming another project, or the invalid generation zero, never reaches custody.
        for key in [
            WireHydrangeaSealedProjectKey(projectUUID: UUID(), generation: 1, box: box),
            WireHydrangeaSealedProjectKey(projectUUID: pin.projectUUID, generation: 0, box: box),
        ] {
            #expect(await fixture.store.installDeliveredProjectKeys(
                source([key]), from: "origin-host")
                == "The origin sent keys that don't belong to this project.")
        }
    }

    @Test func createProjectPassesReceiverNormalizedScpURLToGit() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let offered = "127.0.0.1:/missing-\(UUID().uuidString).git"
        // Round 6j (6j-W3, class T, supervisor addendum P5): by decision H3-D181 no error text names a command line, so
        // the arguments git was given are read through the runner's DEBUG seam `spawnedArguments` (6j-W1), bound here: the
        // clone runs in this task (`addClonedProject` awaits `ProjectCloner.clone`, whose runner call spawns in its own
        // task), so the task-local reaches the spawn. The expectation is unchanged: the receiver-normalised address
        // reaches git right after `--end-of-options`.
        final class Spawned: @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [[String]] = []
            func add(_ arguments: [String]) { lock.withLock { calls.append(arguments) } }
            var all: [[String]] { lock.withLock { calls } }
        }
        let spawned = Spawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        try await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            do {
                _ = try await fixture.store.createProject(WireCreateProjectRequest(
                    gitURL: offered, requestID: "receiver-normalized"))
                Issue.record("the unreachable fixture remote must fail")
            } catch let error as WireError {
                #expect(error.code == .backpressure)
            }
        }
        // The clone call has carried `--end-of-options` before the URL since round 6d (`ProjectCloner.clone`).
        let clone = try #require(
            spawned.all.first { $0.contains("clone") && $0.contains("--end-of-options") },
            "no git clone was spawned (\(spawned.all.count) spawns)")
        let marker = try #require(clone.firstIndex(of: "--end-of-options"))
        // (Round 6k, RJ3-5: failure messages may show the fixture's own arguments: Swift Testing expands the expressions of
        // a failed expectation, `spawned.all` and `clone[marker + 1]` among them. No credential is among them in this test.)
        #expect(marker + 1 < clone.count && clone[marker + 1].hasPrefix("git@127.0.0.1:"))
    }

    // MARK: - §6.1 start receipts

    @Test("a dispatched start records its receipt under the request's payload digest")
    func aDispatchedStartReservesItsReceiptBeforeAnySideEffect() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "start-local", name: "Start", rootPath: fixture.repo.root)
        let pin = makePin(projectUUID: UUID())
        let request = StartChatRequest(
            projectID: project.id, message: "go", requestID: "intent-1",
            materializedCheckout: pin)

        let started = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-1", from: "origin-host")
        #expect(started.sessionID == nil)
        // Marked transient on the wire: "no runtime *yet*" is host state, not an answer about
        // this request, and the sender's same-ID retry must still be able to get one.
        #expect(started.error == transient("This host has no durable Hydrangea runtime."))
        // …and marked with the prefix the *node* tests for, which is the only thing that makes the
        // mark mean anything to the sender.
        #expect(HydrangeaDispatchRefusalClass.isTransient(started.error))

        let receipt = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-1"))
        #expect(
            receipt.payloadDigest
                == HydrangeaMaterializationNaming.startRequestDigest(
                    sourceDeviceID: "origin-host", dispatchIntentID: "intent-1",
                    projectID: project.id, message: "go", model: nil, pin: pin))
        #expect(receipt.sessionID == nil)
        #expect(receipt.terminalError == transient("This host has no durable Hydrangea runtime."))
        #expect(receipt.refusalClass == .transient)
        #expect(!receipt.isTerminal)
    }

    @Test("a dispatched start that claims another origin device is refused")
    func aDispatchedStartThatClaimsAnotherOriginIsRefused() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "spoof-local", name: "Spoof", rootPath: fixture.repo.root)
        let request = StartChatRequest(
            projectID: project.id, message: "go", requestID: "intent-spoof",
            hydrangeaOriginDeviceID: "some-other-mac",
            materializedCheckout: makePin(projectUUID: UUID()))

        let started = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-spoof", from: "origin-host")
        #expect(started.error == "That dispatch claims an origin device it isn't sending from.")

        let receipt = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-spoof"))
        #expect(receipt.terminalError == "That dispatch claims an origin device it isn't sending from.")
        #expect(receipt.sessionID == nil)
    }

    @Test("replaying an intent ID with a different payload is refused")
    func replayingAnIntentIDWithADifferentPayloadIsRefused() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "replay-local", name: "Replay", rootPath: fixture.repo.root)
        let pin = makePin(projectUUID: UUID())
        _ = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "first", requestID: "intent-2",
                materializedCheckout: pin),
            requestID: "intent-2", from: "origin-host")

        let second = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "second", requestID: "intent-2",
                materializedCheckout: pin),
            requestID: "intent-2", from: "origin-host")
        #expect(second.error == "That dispatch ID was already used for a different request.")

        // A different *sender* with the same intent ID is a different receipt entirely.
        let other = try await fixture.database.hydrangeaStartReceipt(
            sourceDeviceID: "other-host", dispatchIntentID: "intent-2")
        #expect(other == nil)
    }

    @Test("a reserved but unfinished receipt settles as interrupted rather than starting again")
    func aReservedButUnfinishedReceiptSettlesAsInterrupted() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "interrupted-local", name: "Interrupted", rootPath: fixture.repo.root)
        let pin = makePin(projectUUID: UUID())
        let request = StartChatRequest(
            projectID: project.id, message: "go", requestID: "intent-3",
            materializedCheckout: pin)
        // Exactly what a launch that died between reserving and starting leaves behind.
        _ = try await fixture.database.reserveHydrangeaStartReceipt(
            HydrangeaDispatchStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-3",
                payloadDigest: HydrangeaMaterializationNaming.startRequestDigest(
                    sourceDeviceID: "origin-host", dispatchIntentID: "intent-3",
                    projectID: project.id, message: "go", model: nil, pin: pin),
                createdAt: now, updatedAt: now))

        let started = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-3", from: "origin-host")
        #expect(
            started.error == "A restart interrupted that dispatch before it produced a session.")
        #expect(started.sessionID == nil)

        let receipt = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-3"))
        #expect(
            receipt.terminalError
                == "A restart interrupted that dispatch before it produced a session.")
    }

    @Test("an unauthenticated dispatched start writes no receipt at all")
    func anUnauthenticatedDispatchedStartWritesNoReceipt() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "anon-local", name: "Anon", rootPath: fixture.repo.root)
        let request = StartChatRequest(
            projectID: project.id, message: "go", requestID: "intent-4",
            materializedCheckout: makePin(projectUUID: UUID()))

        let started = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-4", from: "")
        #expect(
            started.error == "A dispatched start needs an authenticated sender and an intent ID.")
        let receipt = try await fixture.database.hydrangeaStartReceipt(
            sourceDeviceID: "", dispatchIntentID: "intent-4")
        #expect(receipt == nil)
    }

    @Test("a materialized start is refused when this host isn't accepting dispatches")
    func aMaterializedStartIsRefusedWhenDispatchesAreDeclined() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "declined-local", name: "Declined", rootPath: fixture.repo.root)
        UserDefaults.standard.set(false, forKey: MeshDispatchSettings.acceptsKey)
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }

        let started = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "go", requestID: "intent-5",
                materializedCheckout: makePin(projectUUID: UUID())),
            requestID: "intent-5", from: "origin-host")
        #expect(started.error == "This host isn't accepting mesh dispatches.")

        let receipt = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-5"))
        #expect(receipt.terminalError == "This host isn't accepting mesh dispatches.")
    }

    @Test("a transiently refused dispatch re-attempts under the same intent ID")
    func aTransientRefusalLetsTheSameIntentIDReAttempt() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }
        let project = try await seedProject(
            fixture, id: "retry-local", name: "Retry", rootPath: fixture.repo.root)
        let request = StartChatRequest(
            projectID: project.id, message: "go", requestID: "intent-retry",
            materializedCheckout: makePin(projectUUID: UUID()))

        let first = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-retry", from: "origin-host")
        #expect(first.error == transient("This host has no durable Hydrangea runtime."))
        let reserved = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-retry"))
        #expect(reserved.refusalClass == .transient)
        #expect(!reserved.isTerminal)

        // The retry runs the start again instead of replaying the stored refusal — observable
        // because this host's answer changes in between. Before the class existed, the sender's
        // only way past a moment's unavailability was a *new* intent ID, which is exactly the key
        // that must not change: changing it is how one dispatch becomes two sessions.
        UserDefaults.standard.set(false, forKey: MeshDispatchSettings.acceptsKey)
        let second = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-retry", from: "origin-host")
        #expect(second.error == "This host isn't accepting mesh dispatches.")
        let settled = try #require(
            try await fixture.database.hydrangeaStartReceipt(
                sourceDeviceID: "origin-host", dispatchIntentID: "intent-retry"))
        #expect(settled.refusalClass == .terminal)
        #expect(settled.isTerminal)

        // A policy refusal carries no marker, so it is the answer to every later delivery of this
        // key — even once the setting that caused it is gone.
        UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey)
        let third = await fixture.store.startChatAcknowledged(
            request, requestID: "intent-retry", from: "origin-host")
        #expect(third.error == "This host isn't accepting mesh dispatches.")
        #expect(third.sessionID == nil)
    }

    /// The request IDs of the `.startChat` commands the node actually put on the wire, in order.
    private func chatRequestIDs(_ client: AppNodePeerClientRuntime) -> [String?] {
        client.snapshot().sentCommands.compactMap { command in
            if case .chat(let requestID) = command.kind { return requestID }
            return nil
        }
    }

    @Test("a transiently refused start is re-attempted by the node and lands")
    func aTransientReceiverRefusalIsReAttemptedByTheNodeAndLands() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let cloneURL = try await fixture.repo.addPublishablePlaceholderOrigin(
            repository: "transient-redelivery")
        let project = try #require(
            await fixture.store.addProject(
                name: "demo", rootPath: fixture.repo.root, defaultBranch: "main"))
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-commit",
            normalizedRemote: nil, defaultBranch: "main", cloneURL: cloneURL)

        let peerID = "peer-runner"
        let runner = RunnerPresence(
            hostName: "Runner", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: now)
        _ = try await fixture.database.ingestCasts([
            WireCast(
                originHostID: peerID, channel: MeshCastChannel.runnerPresence, castSeq: 1,
                mode: .state, key: peerID, typeID: RunnerPresence.typeID,
                payload: try #require(runner.encodedCastPayload()), sentAt: now)
        ])
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let client = try #require(runtime.clientRuntime())
        client.emitPresence([
            MeshReadinessFixture.readyPeer(peerID, label: "Runner", canAcknowledgeDispatch: true)
        ])
        #expect(
            await hydrangeaEventually {
                await MainActor.run { fixture.store.meshPeers.contains { $0.deviceID == peerID } }
            })

        // The receiver's own text for the one condition that is host state rather than a judgement
        // about the request: the durability runtime attaches asynchronously, so a dispatch that
        // arrives a second early must not burn its intent ID. Produced here by the receiver's
        // marker, so this end of the exchange cannot drift from the other by a literal.
        let notYetRunning = AppStore.transientStartRefusal(
            "This host has no durable Hydrangea runtime.")
        // The two halves that have to agree, stated side by side: what the receiver marks, and what
        // the dispatching node reads. A refusal carrying no marker is terminal to the node — which
        // is the control that makes the re-attempt below mean something.
        #expect(HydrangeaDispatchRefusalClass.isTransient(notYetRunning))
        #expect(!HydrangeaDispatchRefusalClass.isTransient("This host isn't accepting mesh dispatches."))

        let landed = SessionID(rawValue: "session-after-retry")
        let deliveries = ReplyDeliveryCount()
        client.autoAnswerProjectCreated { requestID in
            WireProjectCreated(requestID: requestID, projectID: ProjectID.generate(), name: "demo")
        }
        client.autoAnswerChat { requestID in
            // First delivery refuses transiently; the runtime has attached by the second. Nothing
            // else about the destination changes, so the only thing that can turn one delivery into
            // two is the node reading the mark.
            deliveries.next() == 0
                ? WireChatStarted(requestID: requestID, error: notYetRunning)
                : WireChatStarted(requestID: requestID, sessionID: landed)
        }

        let landing = await fixture.store.dispatchChatToMesh(project: project, message: "hello")

        #expect(landing?.hostID == peerID)
        #expect(landing?.sessionID == landed)
        #expect(client.recordedCreateProjectRequests().map(\.gitURL) == [cloneURL])
        // Re-asked, not re-ordered: the second attempt carries the *same* intent ID, which is the
        // whole point of classifying the refusal. A sender that answered a transient refusal with a
        // fresh ID would be ordering a second session rather than re-asking for the first.
        let chats = chatRequestIDs(client)
        #expect(chats.count == 2)
        #expect(chats.first == chats.last)
        #expect(chats.allSatisfy { $0 != nil })

        await fixture.store.stopSyncServer()
    }

    // MARK: - §7.2 orphaned materializations

    /// A pin whose dispatcher and whose *writer lane* are different devices — the shape that makes
    /// the release seam non-obvious, and the only shape in which keying the namespace binding and
    /// the applied-pin marker differently is observable at all.
    private func makeDispatchedPin(projectUUID: UUID) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: "origin-host", projectUUID: projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .history, writerDeviceID: "writer-mac",
                manifestID: "manifest-history", ownerGeneration: 1, snapshotSeq: 7,
                keyGeneration: nil),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .worktreeSnapshot, writerDeviceID: "writer-mac",
                manifestID: "manifest-root", ownerGeneration: 1, snapshotSeq: 9,
                keyGeneration: nil),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA)],
            headBranch: "main", headTipSHA: Self.tipA)
    }

    /// The durable residue of a materialization that finished: the namespace binding and the
    /// applied-pin marker, both written inside the one registration transaction and both keyed —
    /// exactly as `AppStore.appliedPinRecord` keys them — on the pin's origin device.
    private func seedMaterializedNamespace(
        _ fixture: AppStoreHydrangeaFixture, project: Project, pin: HydrangeaMaterializationPin
    ) async throws {
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: pin.projectUUID,
                sourceDeviceID: pin.sourceDeviceID, createdAt: now))
        try await fixture.database.upsertHydrangeaAppliedProjectPin(
            HydrangeaAppliedProjectPinRecord(
                localProjectID: project.id, sourceProjectUUID: pin.projectUUID,
                sourceDeviceID: pin.sourceDeviceID,
                historyManifestID: pin.history.manifestID,
                rootCheckoutManifestID: pin.rootCheckout.manifestID, pin: pin,
                commonGitDirectory: (project.rootPath as NSString).appendingPathComponent(".git"),
                promisedCommitSHAs: [Self.tipA], promisedTreeSHAs: [Self.treeA], verifiedAt: now))
    }

    @Test("a terminal start releases the materialization it was refused for")
    func aTerminalStartReleasesItsOrphanedMaterialization() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }
        let project = try await seedProject(
            fixture, id: "orphan-local", name: "Orphan", rootPath: fixture.repo.root)
        let pin = makeDispatchedPin(projectUUID: UUID())
        try await seedMaterializedNamespace(fixture, project: project, pin: pin)
        UserDefaults.standard.set(false, forKey: MeshDispatchSettings.acceptsKey)

        let started = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "go", requestID: "intent-orphan",
                materializedCheckout: pin),
            requestID: "intent-orphan", from: "origin-host")
        #expect(started.error == "This host isn't accepting mesh dispatches.")

        // Acquisition and start are two exchanges and only the first creates anything, so a start
        // this host will refuse forever leaves the namespace held for nobody. Both durable rows go:
        // a marker left behind re-tenants the namespace by itself, and the eviction planner reads
        // the rows rather than the receipt.
        #expect(try await fixture.database.hydrangeaNamespaceBindings().isEmpty)
        #expect(try await fixture.database.hydrangeaAppliedProjectPins().isEmpty)
        // The project row and its repository are the user's, not the dispatch's: releasing the
        // tenancy lets the planner reclaim the *content*, and deleting either would be a different
        // and much larger decision.
        #expect(fixture.store.projects.map(\.id) == [project.id])
        #expect(FileManager.default.fileExists(atPath: project.rootPath))
    }

    @Test("a transiently refused start releases nothing the retry will need")
    func aTransientStartReleasesNothing() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = try await seedProject(
            fixture, id: "held-local", name: "Held", rootPath: fixture.repo.root)
        let pin = makeDispatchedPin(projectUUID: UUID())
        try await seedMaterializedNamespace(fixture, project: project, pin: pin)

        // No durable runtime: the same attempt, still unanswered. Releasing here would throw away
        // the content the sender's next delivery of this very intent ID is about to start on.
        let started = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "go", requestID: "intent-held",
                materializedCheckout: pin),
            requestID: "intent-held", from: "origin-host")
        #expect(started.error == transient("This host has no durable Hydrangea runtime."))

        #expect(try await fixture.database.hydrangeaNamespaceBindings().count == 1)
        #expect(try await fixture.database.hydrangeaAppliedProjectPins().count == 1)
    }

    @Test("a namespace with a dispatched session in it is left alone by a terminal refusal")
    func aNamespaceWithALiveDispatchedSessionIsNotReleased() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        defer { UserDefaults.standard.removeObject(forKey: MeshDispatchSettings.acceptsKey) }
        let project = try await seedProject(
            fixture, id: "occupied-local", name: "Occupied", rootPath: fixture.repo.root)
        let pin = makeDispatchedPin(projectUUID: UUID())
        try await seedMaterializedNamespace(fixture, project: project, pin: pin)
        // An earlier dispatch already runs on this applied content.
        let session = Session(
            id: SessionID(rawValue: "session-occupied"), projectID: project.id,
            backend: .claudeCode, title: "Dispatched",
            transcriptPath: (fixture.repo.container as NSString)
                .appendingPathComponent("session-occupied.jsonl"),
            createdAt: now, updatedAt: now)
        try await fixture.database.saveSession(session)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue, originDeviceID: "origin-host"))
        UserDefaults.standard.set(false, forKey: MeshDispatchSettings.acceptsKey)

        let started = await fixture.store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "go", requestID: "intent-occupied",
                materializedCheckout: pin),
            requestID: "intent-occupied", from: "origin-host")
        #expect(started.error == "This host isn't accepting mesh dispatches.")

        // This refusal is about one dispatch, not about the namespace: the running session's
        // checkout is exactly what the marker proves, and releasing it would pull the content out
        // from under work that is already going.
        #expect(try await fixture.database.hydrangeaNamespaceBindings().count == 1)
        #expect(try await fixture.database.hydrangeaAppliedProjectPins().count == 1)
    }

    /// A project row whose only job is to be *named* by one of the start lookup's rungs.
    private func seedNamedProject(
        _ fixture: AppStoreHydrangeaFixture, id: String, name: String
    ) async throws -> Project {
        let root = (fixture.repo.container as NSString).appendingPathComponent(id)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return try await seedProject(fixture, id: id, name: name, rootPath: root)
    }

    /// An applied-pin marker for `pin` under an explicitly chosen key, so a test can write the key
    /// the receiver *should* use and the one it must not.
    private func appliedMarker(
        for pin: HydrangeaMaterializationPin, keyedOn sourceDeviceID: String,
        naming project: Project
    ) -> HydrangeaAppliedProjectPinRecord {
        HydrangeaAppliedProjectPinRecord(
            localProjectID: project.id, sourceProjectUUID: pin.projectUUID,
            sourceDeviceID: sourceDeviceID, historyManifestID: pin.history.manifestID,
            rootCheckoutManifestID: pin.rootCheckout.manifestID, pin: pin,
            commonGitDirectory: (project.rootPath as NSString).appendingPathComponent(".git"),
            promisedCommitSHAs: [Self.tipA], promisedTreeSHAs: [Self.treeA], verifiedAt: now)
    }

    @Test("a dispatched start resolves its project on the pin's origin, not the writer lane")
    func aMaterializedStartKeysItsRungsOnTheOrigin() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let applied = try await seedNamedProject(fixture, id: "applied-local", name: "Applied")
        let decoy = try await seedNamedProject(fixture, id: "decoy-local", name: "Decoy")
        let bound = try await seedNamedProject(fixture, id: "bound-local", name: "Bound")
        let requested = try await seedNamedProject(
            fixture, id: "requested-local", name: "Requested")

        let started = makeDispatchedPin(projectUUID: UUID())
        #expect(started.sourceDeviceID != started.history.writerDeviceID)
        // Both markers are for this same pin, differing only in the key. The origin-keyed one is
        // what `AppStore.appliedPinRecord` writes; the writer-lane-keyed one is what the marker
        // *used* to be keyed on, and is here so that reverting the key is a failing test rather
        // than a silent change of which project a dispatch starts in.
        try await fixture.database.upsertHydrangeaAppliedProjectPin(
            appliedMarker(for: started, keyedOn: started.sourceDeviceID, naming: applied))
        try await fixture.database.upsertHydrangeaAppliedProjectPin(
            appliedMarker(for: started, keyedOn: started.history.writerDeviceID, naming: decoy))
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: bound.id, sourceProjectUUID: started.projectUUID,
                sourceDeviceID: started.sourceDeviceID, createdAt: now))

        let resolved = await fixture.store.materializedStartProject(
            for: started, requested: requested.id)
        #expect(resolved?.id == applied.id)
        #expect(resolved?.id != decoy.id)

        // Rung two, for a namespace materialized before any start ever arrived: keyed on the same
        // origin, so the authoritative rung and its fallback cannot answer about different
        // projects once a pin's content is written on a lane its origin does not own.
        let unstarted = makeDispatchedPin(projectUUID: UUID())
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: bound.id, sourceProjectUUID: unstarted.projectUUID,
                sourceDeviceID: unstarted.sourceDeviceID, createdAt: now))
        #expect(
            await fixture.store.materializedStartProject(
                for: unstarted, requested: requested.id)?.id == bound.id)

        // Rung three. "The origin calls it X" is consulted only when nothing local was recorded
        // for this namespace at all.
        let unknown = makeDispatchedPin(projectUUID: UUID())
        #expect(
            await fixture.store.materializedStartProject(
                for: unknown, requested: requested.id)?.id == requested.id)
    }

    // MARK: - Pure decisions

    @Test("the applied-pin marker writes down every promised object exactly once")
    func appliedPinRecordWritesDownEveryPromisedObjectExactlyOnce() async throws {
        let uuid = UUID()
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: "dispatcher", projectUUID: uuid,
            history: HydrangeaPinnedHead(
                projectUUID: uuid, stream: .history, writerDeviceID: "writer-mac",
                manifestID: "history-1", ownerGeneration: 1, snapshotSeq: 3, keyGeneration: nil),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: "writer-mac",
                manifestID: "root-1", ownerGeneration: 1, snapshotSeq: 4, keyGeneration: nil),
            branches: [
                HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA),
                // The head branch repeats the pinned tip: the marker must not record it twice.
                HydrangeaPinnedBranch(ref: "refs/heads/feature", tipSHA: Self.tipB),
            ],
            headBranch: "feature", headTipSHA: Self.tipB)
        let materialized = HydrangeaMaterializedProject(
            projectID: ProjectID(rawValue: "local-1"), verifiedRepositoryPath: "/tmp/repo",
            commonGitDirectory: "/tmp/repo/.git",
            appliedPin: HydrangeaAppliedProjectPin(
                projectID: ProjectID(rawValue: "local-1"), sourceProjectUUID: uuid,
                writerDeviceID: "writer-mac", historyManifestID: "history-1",
                rootCheckoutManifestID: "root-1"),
            objects: HydrangeaPinnedCheckoutObjects(
                branchTipSHA: Self.tipB, worktreeTreeSHA: Self.treeA, indexTreeSHA: Self.treeB))

        let record = AppStore.appliedPinRecord(
            materialized, pin: pin, localProjectID: ProjectID(rawValue: "local-1"), at: now)

        #expect(record.promisedCommitSHAs == [Self.tipA, Self.tipB].sorted())
        #expect(record.promisedTreeSHAs == [Self.treeA, Self.treeB].sorted())
        #expect(record.commonGitDirectory == "/tmp/repo/.git")
        // The *origin* keys the marker, because that is what keys the namespace binding written
        // beside it in the same transaction. Keying one on the dispatcher and the other on the
        // writer lane costs nothing while a single Mac is both, and silently splits the two the
        // first time a pin's content was written somewhere its origin did not write it.
        #expect(record.sourceDeviceID == "dispatcher")
        #expect(record.historyManifestID == "history-1")
        #expect(record.rootCheckoutManifestID == "root-1")
        // The writer lane is not lost by that, because the proof a peer matches against is read
        // from the pin rather than from the record's key. This is the half that must not follow
        // the key: a peer decides whether remote custody covers this content by comparing
        // `writerDeviceID` to the pinned head's lane.
        #expect(record.appliedPin.writerDeviceID == "writer-mac")
        #expect(record.appliedPin.writerDeviceID == pin.history.writerDeviceID)
        #expect(record.appliedPin.writerDeviceID != record.sourceDeviceID)
        #expect(record.appliedPin == materialized.appliedPin)
    }

    @Test("an unmerged index leaves the index tree out rather than inventing one")
    func anUnmergedIndexLeavesTheIndexTreeOut() async throws {
        let uuid = UUID()
        let pin = makePin(projectUUID: uuid, writer: "writer-mac")
        let materialized = HydrangeaMaterializedProject(
            projectID: ProjectID(rawValue: "local-2"), verifiedRepositoryPath: "/tmp/repo",
            commonGitDirectory: "/tmp/repo/.git",
            appliedPin: HydrangeaAppliedProjectPin(
                projectID: ProjectID(rawValue: "local-2"), sourceProjectUUID: uuid,
                writerDeviceID: "writer-mac", historyManifestID: "manifest-history",
                rootCheckoutManifestID: "manifest-root"),
            objects: HydrangeaPinnedCheckoutObjects(
                branchTipSHA: Self.tipA, worktreeTreeSHA: Self.treeA, indexTreeSHA: nil))

        let record = AppStore.appliedPinRecord(
            materialized, pin: pin, localProjectID: ProjectID(rawValue: "local-2"), at: now)
        #expect(record.promisedTreeSHAs == [Self.treeA])
        #expect(record.promisedCommitSHAs == [Self.tipA])
    }

    @Test("a stale-pin repair names the origin's project, not this host's")
    func aStalePinRepairNamesTheOriginProject() async throws {
        let uuid = UUID()
        let pin = makePin(projectUUID: uuid)
        let adopted = Project(
            id: ProjectID(rawValue: "local-adopted"), name: "Adopted here",
            rootPath: "/tmp/adopted", defaultBranch: "trunk", createdAt: now)

        let descriptor = AppStore.materializationRepairDescriptor(pin: pin, project: adopted)

        // The engine checks identity against the namespace the content was published under, which
        // is the origin's project. An adopted project's local ID is this host's own and is *not*
        // that — so naming it here made every repair of an adopted project answer with an identity
        // conflict, which is the one case the repair exists to fix.
        #expect(descriptor.projectID == ProjectID(rawValue: uuid.uuidString))
        #expect(descriptor.projectID != adopted.id)
        // The facts that describe only the destination still come from the destination.
        #expect(descriptor.name == "Adopted here")
        #expect(descriptor.defaultBranch == "trunk")
        // No repository fingerprint is asserted on the origin's behalf: the destination is already
        // chosen, and a fact invented here could only ever contradict the one it published.
        #expect(descriptor.rootCommitSHA == nil)
        #expect(descriptor.normalizedRemote == nil)
        #expect(descriptor.cloneURL == nil)
    }

    @Test("a failure message names the rung without leaking a path, device or manifest")
    func theFailureMessageNeverLeaksLocalDetail() async throws {
        let secret = "/Users/someone/.nucleic/control/private-project"
        let errors: [HydrangeaMaterializationError] = [
            .offline,
            .identityConflict(secret),
            .invalidRefName(secret),
            .invalidObjectID(secret),
            .keyGenerationUnavailable(projectUUID: UUID(), generation: 4),
            .malformedPin(secret),
            .acquisitionIncomplete(secret),
            .objectVerificationFailed(secret),
            .refInstallFailed(secret),
            .repositoryUnavailable(secret),
            .storedHeadStale(secret),
        ]
        for error in errors {
            let message = AppStore.materializationFailureMessage(error)
            #expect(!message.contains(secret))
            #expect(!message.contains("/"))
            #expect(message.hasSuffix("."))
        }
        // An error from somewhere else says only that it failed, never what it was.
        #expect(
            AppStore.materializationFailureMessage(
                WireError(code: .unsupported, message: secret))
                == "This host couldn't materialize that project.")
    }
}

/// How many times a stubbed peer has answered, counted off the main actor because the node's send
/// runs wherever it likes. A plain captured `var` would be a data race the compiler is right to
/// refuse, and a `@MainActor` one would deadlock the very hop the node is in the middle of.
private final class ReplyDeliveryCount: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = 0

    /// The number of answers given *before* this one.
    func next() -> Int {
        lock.withLock {
            defer { delivered += 1 }
            return delivered
        }
    }
}
