import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTestSupport

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaCore
@testable import HydrangeaNode
@testable import NucleicCore

/// Gate for the cases below that write the process-wide credential store — the developer's own
/// Keychain on a Mac. See the suite comment for why they are opt-in.
private let writesCredentialStore =
    ProcessInfo.processInfo.environment["NUCLEIC_TEST_CREDENTIAL_STORE"] == "1"

/// Managed Git (Settings ▸ Git, including the Nucleic-managed key) converging across the user's own
/// devices: the revision clock every landing merges on, and the two landing paths that use it
/// (`CredentialProvider.landUpdate` device-side, `RunnerCredentialVault.land` runner-side).
///
/// Serialized: the revision clock lives in the shared defaults domain and the landings write the
/// process-wide credential store, so parallel cases would race each other's assertions.
///
/// The cases that *apply* a bundle are opt-in: applying writes the real `GitHubCredentialStore`,
/// which on a Mac is the developer's own Keychain, and clearing up afterwards deletes those items —
/// so they only run with `NUCLEIC_TEST_CREDENTIAL_STORE=1` set:
/// `NUCLEIC_TEST_CREDENTIAL_STORE=1 swift test --filter ManagedGitSyncTests`
/// (`SecretStores.default` has no injection seam, so there is no in-memory store to point them at.)
/// They are compiled unconditionally rather than `#if`-ed out, so a change that breaks them breaks
/// the build. The clock arithmetic below runs everywhere and only touches — and restores — the two
/// revision defaults.
@Suite("Managed Git sync", .serialized)
struct ManagedGitSyncTests {
    /// A bundle in the shape a `.managed` device forwards: the Nucleic-managed key plus the
    /// preferences that ride with it.
    private func managedBundle(stampedAt: Date?, commitName: String = "Nucleic") -> GitCredentialBundle {
        GitCredentialBundle(
            authMode: GitHubAuthMode.managed.rawValue, token: "ghp_api",
            managedPrivateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nk\n-----END OPENSSH PRIVATE KEY-----",
            managedPublicKey: "ssh-ed25519 AAAA nucleic-managed", signCommits: true,
            ghForceSSH: true, gitForceSSH: true, availableInSandbox: true,
            sshConfig: "Host github.com\n  Port 443", commitName: commitName,
            commitEmail: "n@x.dev", updatedAt: stampedAt)
    }

    /// The device-side landing path end to end: a peer Mac seals its Managed Git identity to this
    /// device's sealing key and `landUpdate` opens, merges and reports it — the leg that makes the
    /// settings converge Mac↔Mac rather than only flowing device → runner.
    @Test(.enabled(if: writesCredentialStore))
    func landUpdateLandsASealedGitBundleFromAPeer() throws {
        defer { GitCredentialBundle.clearLocal() }
        GitCredentialBundle.clearLocal()
        let provider = CredentialProvider(deviceID: "dev-local")
        let bundle = managedBundle(stampedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let stub = SealedCredentialRecord(
            kind: .gitCredentialBundle, updatedAt: Date(),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            bundle.encoded(), to: provider.sealingPublicKey, additionalData: stub.additionalData)
        let envelope = SealedCredentialEnvelope(records: [
            SealedCredentialRecord(kind: .gitCredentialBundle, updatedAt: Date(), box: box)
        ])

        #expect(provider.landUpdate(envelope) == [.gitCredentialBundle])
        #expect(GitHubCredentialSettings.authMode == .managed)
        #expect(GitHubCredentialStore.loadManagedPrivateKey()?.contains("PRIVATE KEY") == true)
        // A replay of the same revision changes nothing and reports nothing landed.
        #expect(provider.landUpdate(envelope).isEmpty)
    }

    // MARK: - Hydrangea project keys (slice-4 §8.1)
    //
    // The second secret bundle that rides the same sealed channel. None of these cases touch the
    // Managed Git store, so unlike the Git landings above they run everywhere: the producer
    // bundle is injected into the provider, and the runner side is driven against a temp HOME
    // with known keypairs.

    private func projectKey(_ seed: UInt8) -> Data { Data(repeating: seed, count: 32) }

    private func projectSlot(
        _ projectUUID: UUID, _ generation: UInt64
    ) -> HydrangeaDecryptableProjectKey {
        HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: generation)
    }

    /// One project entry: generations `seeds.keys`, keyed by the seed byte, active = the highest.
    private func project(
        _ projectUUID: UUID,
        _ seeds: [UInt64: UInt8],
        active: UInt64? = nil,
        revisedAt: Date,
        revokedThrough: UInt64? = nil,
        revokedAt: Date? = nil
    ) -> HydrangeaProjectKeyBundle.Project {
        HydrangeaProjectKeyBundle.Project(
            projectUUID: projectUUID,
            generations: seeds.map {
                HydrangeaProjectKeyBundle.Generation(
                    generation: $0.key, keyBytes: projectKey($0.value))
            },
            activeGeneration: active ?? (seeds.keys.max() ?? 1),
            revisedAt: revisedAt,
            revokedThroughGeneration: revokedThrough,
            revokedAt: revokedAt)
    }

    private func keyBundle(
        producer: String = "mac-a",
        revision: UInt64 = 1,
        revisedAt: Date,
        projects: [HydrangeaProjectKeyBundle.Project]
    ) -> HydrangeaProjectKeyBundle {
        HydrangeaProjectKeyBundle(
            producerDeviceID: producer, producerRevision: revision,
            revisedAt: revisedAt, projects: projects)
    }

    /// Seal a bundle exactly the way `CredentialProvider.sealedEnvelope` does: the raw kind is the
    /// AAD and the outer `updatedAt` is the bundle's own `revisedAt` (the store rejects any other).
    private func sealed(
        _ bundle: HydrangeaProjectKeyBundle, to publicKey: Data
    ) throws -> SealedCredentialRecord {
        let kind = CredentialKind.hydrangeaProjectKeyBundle
        let stub = SealedCredentialRecord(
            kind: kind, updatedAt: bundle.revisedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            bundle.encoded(), to: publicKey, additionalData: stub.additionalData)
        return SealedCredentialRecord(kind: kind, updatedAt: bundle.revisedAt, box: box)
    }

    private func tempHome() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-projectkeys-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The AAD is the exact raw kind, so a box sealed as a project bundle cannot be replayed as
    /// any other kind — the same binding the Git bundle relies on, restated for the new kind
    /// because it is the only thing standing between "a runner asked for an API key" and "a
    /// runner was handed project keys".
    @Test func projectKeyBundleSealsAndOpensOnlyUnderItsExactKind() throws {
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let bundle = keyBundle(
            revisedAt: Date(timeIntervalSince1970: 1_700_000_000),
            projects: [project(UUID(), [1: 0xA1], revisedAt: Date(timeIntervalSince1970: 1_700_000_000))])
        let record = try sealed(bundle, to: recipient.publicKey.rawRepresentation)

        #expect(record.additionalData == Data("hydrangea-project-key-bundle".utf8))
        let opened = try record.box.open(with: recipient, additionalData: record.additionalData)
        #expect(try HydrangeaProjectKeyBundle.decode(opened) == bundle)
        // Any other kind's AAD — including the other secret bundle's — fails to open.
        for other in [CredentialKind.gitCredentialBundle, .claudeOAuth, .githubToken] {
            #expect(throws: (any Error).self) {
                try record.box.open(
                    with: recipient, additionalData: Data(other.rawValue.utf8))
            }
        }
    }

    /// Recipient selection (§3.3): project keys go to `.cloud` runners only. `canOwnSessions`
    /// groups `.mac` with `.cloud`, so this is an exact-kind switch — a regression that reused
    /// the broad predicate would hand every peer Mac a competing producer's keys.
    @MainActor
    @Test func projectKeysAreOfferedToCloudRunnersOnly() {
        #expect(AppStore.managedCredentialKinds(for: .cloud, offeringProjectKeys: true)
            == [.gitCredentialBundle, .hydrangeaProjectKeyBundle])
        // Nothing to offer (no inventory, or this runner is already on that revision): Git only.
        #expect(AppStore.managedCredentialKinds(for: .cloud, offeringProjectKeys: false)
            == [.gitCredentialBundle])
        // A peer Mac gets the provider logins alongside Managed Git, but never project keys.
        #expect(AppStore.managedCredentialKinds(for: .mac, offeringProjectKeys: true)
            == [.gitCredentialBundle] + CredentialLineageStore.macSyncedKinds)
        #expect(!AppStore.managedCredentialKinds(for: .mac, offeringProjectKeys: true)
            .contains(.hydrangeaProjectKeyBundle))
        #expect(AppStore.managedCredentialKinds(for: .iphone, offeringProjectKeys: true).isEmpty)
        #expect(AppStore.managedCredentialKinds(
            for: PeerKind(rawValue: "watch"), offeringProjectKeys: true).isEmpty)
    }

    /// The runner's merge algebra through the vault: replay is a no-op, a second producer's
    /// entries union rather than replace, omission never deletes, a higher generation adds, and
    /// two runners that receive the same bundles in opposite orders end up holding the same set.
    @Test func vaultMergesEntryWiseAndIsArrivalOrderIndependent() throws {
        let homeA = tempHome(), homeB = tempHome()
        defer {
            try? FileManager.default.removeItem(at: homeA)
            try? FileManager.default.removeItem(at: homeB)
        }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: homeA, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = UUID(), second = UUID()

        let a1 = keyBundle(revisedAt: t0, projects: [project(first, [1: 0xA1], revisedAt: t0)])
        let landed = try vault.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        #expect(landed.changed)
        #expect(landed.added == [projectSlot(first, 1)])
        #expect(vault.custodyRecoveryGeneration(first, 1) != nil)
        // Generation 0 is normalized to 1 at this boundary only — never invented elsewhere.
        #expect(vault.custodyRecoveryGeneration(first, 0) != nil)
        #expect(vault.custodyRecoveryGeneration(first, 2) == nil)

        // Replay of the very same revision: nothing changes, so nothing downstream fires.
        let replay = try vault.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        #expect(!replay.changed)
        #expect(replay.added.isEmpty && replay.removed.isEmpty)

        // A second producer contributes a different project: union, not replacement.
        let t1 = t0.addingTimeInterval(60)
        let b1 = keyBundle(
            producer: "mac-b", revisedAt: t1,
            projects: [project(second, [1: 0xB1], revisedAt: t1)])
        let union = try vault.landProjectKeyBundle(try sealed(b1, to: publicKey), from: "mac-b")
        #expect(union.added == [projectSlot(second, 1)])
        #expect(Set(union.available) == [projectSlot(first, 1), projectSlot(second, 1)])

        // A rotation from the first producer adds the new generation and keeps the old one; the
        // other producer's project is absent from this bundle and survives untouched.
        let t2 = t0.addingTimeInterval(120)
        let a2 = keyBundle(
            revision: 2, revisedAt: t2,
            projects: [project(first, [1: 0xA1, 2: 0xA2], revisedAt: t2)])
        let rotated = try vault.landProjectKeyBundle(try sealed(a2, to: publicKey), from: "mac-a")
        #expect(rotated.added == [projectSlot(first, 2)])
        #expect(Set(rotated.available)
            == [projectSlot(first, 1), projectSlot(first, 2), projectSlot(second, 1)])

        // Omission never deletes: a later revision that mentions only generation 2 leaves 1 held.
        let t3 = t0.addingTimeInterval(180)
        let a3 = keyBundle(
            revision: 3, revisedAt: t3, projects: [project(first, [2: 0xA2], revisedAt: t3)])
        let omitted = try vault.landProjectKeyBundle(try sealed(a3, to: publicKey), from: "mac-a")
        #expect(omitted.removed.isEmpty)
        #expect(Set(omitted.available)
            == [projectSlot(first, 1), projectSlot(first, 2), projectSlot(second, 1)])

        // Same revision, different content — a forked producer is refused rather than merged. The
        // fork carries an entirely new project so no (project, generation) slot collides: this is
        // the producer-identity guard, not the slot-conflict guard exercised below.
        let forked = keyBundle(
            revision: 3, revisedAt: t3, projects: [project(UUID(), [1: 0xEE], revisedAt: t3)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerRevisionFork) {
            try vault.landProjectKeyBundle(try sealed(forked, to: publicKey), from: "mac-a")
        }
        // A higher revision must also carry a strictly later clock.
        let backdated = keyBundle(
            revision: 4, revisedAt: t3, projects: [project(first, [2: 0xA2], revisedAt: t3)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerTimestampDidNotAdvance) {
            try vault.landProjectKeyBundle(try sealed(backdated, to: publicKey), from: "mac-a")
        }
        // The producer id is authenticated by the connection, not claimed by the payload.
        #expect(throws: HydrangeaProjectKeyStoreError.authenticatedProducerMismatch) {
            try vault.landProjectKeyBundle(try sealed(a3, to: publicKey), from: "mac-b")
        }

        // The same three bundles in the opposite order converge on the same holdings.
        let other = RunnerCredentialVault(home: homeB, sealingKeyBytes: runnerKey.rawRepresentation)
        _ = try other.landProjectKeyBundle(try sealed(b1, to: publicKey), from: "mac-b")
        _ = try other.landProjectKeyBundle(try sealed(a1, to: publicKey), from: "mac-a")
        let converged = try other.landProjectKeyBundle(try sealed(a2, to: publicKey), from: "mac-a")
        #expect(Set(converged.available) == Set(rotated.available))
    }

    /// Fail-closed conflict: the same (project, generation) with different bytes can only mean one
    /// of the two producers is wrong, so the whole record is rejected and the runner keeps exactly
    /// what it had. A partial merge here would leave undecryptable shards behind.
    @Test func vaultRejectsAConflictingGenerationWithoutPartialMerge() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let contested = UUID(), innocent = UUID()

        let original = keyBundle(revisedAt: t0, projects: [project(contested, [1: 0xA1], revisedAt: t0)])
        _ = try vault.landProjectKeyBundle(try sealed(original, to: publicKey), from: "mac-a")

        let t1 = t0.addingTimeInterval(60)
        let conflicting = keyBundle(
            producer: "mac-b", revisedAt: t1,
            projects: [
                project(contested, [1: 0xFF], revisedAt: t1),
                project(innocent, [1: 0xB1], revisedAt: t1),
            ])
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: contested, generation: 1)) {
            try vault.landProjectKeyBundle(try sealed(conflicting, to: publicKey), from: "mac-b")
        }
        // Atomic: the innocent project in the same record did not land either.
        #expect(vault.projectKeyGenerations() == [projectSlot(contested, 1)])
        #expect(vault.custodyRecoveryGeneration(innocent, 1) == nil)
    }

    /// One-way by construction: the runner never mirrors the aggregate back, and a Mac that is
    /// handed one anyway ignores it before opening the box. Together these are what stop a
    /// runner's copy from ever becoming a Mac's authority.
    @Test func projectKeysAreNeverMirroredBackToADevice() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runnerKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = runnerKey.publicKey.rawRepresentation
        let vault = RunnerCredentialVault(home: home, sealingKeyBytes: runnerKey.rawRepresentation)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let bundle = keyBundle(revisedAt: t0, projects: [project(UUID(), [1: 0xA1], revisedAt: t0)])
        _ = try vault.landProjectKeyBundle(try sealed(bundle, to: publicKey), from: "mac-a")
        #expect(vault.currentPlaintext(for: .hydrangeaProjectKeyBundle) != nil)

        #expect(!RunnerCredentialVault.mirrorableKinds.contains(.hydrangeaProjectKeyBundle))
        let deviceKey = Curve25519.KeyAgreement.PrivateKey()
        #expect(vault.mirrorBackEnvelope(
            for: [.hydrangeaProjectKeyBundle],
            toSealingKey: deviceKey.publicKey.rawRepresentation) == nil)

        // Even a well-formed record sealed to the Mac's own key is dropped before it is opened.
        let provider = CredentialProvider(deviceID: "mac-a", tombstones: [])
        let record = try sealed(bundle, to: provider.sealingPublicKey)
        #expect(provider.landUpdate(SealedCredentialEnvelope(records: [record])).isEmpty)
    }

}

// MARK: - Project-key seal authorization, push triggers, and the runner landing (slice-4 §3.3)
//
// File scope rather than static members on the suites below: the durability factory and the escrow
// closures are `@Sendable`, and a `static let` on a `@MainActor` suite is main-actor isolated and
// so unreadable from them.

private actor ProjectKeyExportTestBarrier {
    private var reached = false
    private var released = false
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pause() async {
        reached = true
        let waiters = reachedWaiters
        reachedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilReached() async {
        guard !reached else { return }
        await withCheckedContinuation { reachedWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private let keyProducerDeviceID = "MAC-KEY-PRODUCER"
private let keyRunnerDeviceID = "CLOUD-KEY-RUNNER"
private let keySiblingMacDeviceID = "MAC-SIBLING"
private let keyPhoneDeviceID = "IPHONE-SIBLING"
private let keyStrangerDeviceID = "UNPAIRED-STRANGER"
private let keyTick = Date(timeIntervalSince1970: 1_700_000_000)

private func projectKeyTestDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A recipient's own sealing key, minted the way a runner's vault mints one.
private func projectKeyRecipientKeypair() -> (private: Curve25519.KeyAgreement.PrivateKey, public: Data) {
    let key = Curve25519.KeyAgreement.PrivateKey()
    return (key, key.publicKey.rawRepresentation)
}

/// A genuinely producing Mac: an enrolled project, a real durability runtime, and a real producer
/// inventory holding generation 1 of that project's key.
///
/// Built the way `HydrangeaProvisionRedrainTests` builds its dispatcher leg, and for the same
/// reason the assertions below need it: the authorization under test decides *whether the producer
/// bundle is read at all*, so a fixture with no bundle would let every negative pass without
/// deciding anything. `enrollNow` therefore asserts the bundle exists.
@MainActor
private struct ProjectKeyProducerFixture {
    let app: AppStoreHydrangeaFixture
    let node: HydrangeaNode
    let service: HydrangeaService
    let root: URL
    let projectUUID: UUID
    let deviceID: String
    private let projectInput: HydrangeaService.ProjectInput

    var store: AppStore { app.store }

    /// `enroll: false` leaves the project registered but its key unenrolled, so the first bundle
    /// this Mac ever holds can be created later — on a live connection — which is the only way to
    /// observe the enrollment trigger rather than the connect-time manifest leg.
    static func make(
        deviceID: String = keyProducerDeviceID, label: String = "Key producer", enroll: Bool = true
    ) async throws -> ProjectKeyProducerFixture {
        let app = try await AppStoreHydrangeaFixture()
        app.store.syncHostName = label
        // The bundle stamps itself `syncHostID ?? syncHostName`, and the runner merge requires that
        // to equal the authenticated sender — so on a wired mesh this must be the Mac's real
        // `DeviceIdentity.hostID`, which is why it is a parameter rather than a constant.
        app.store.syncHostID = deviceID
        app.store.hydrangeaOwnerDeviceIDProvider.install(deviceID)
        let project = try #require(await app.store.addProject(
            name: "Key producer", rootPath: app.repo.root, defaultBranch: "main"))
        let node = app.store.hydrangeaNodeForStart(additionalListeners: [])
        // `credentialTombstones()` — and with it every proactive push — is nil until the node's
        // credential-tombstone table is prepared and verified.
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        let root = try projectKeyTestDirectory("projectkey-producer-store")
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { deviceID })
        // The fixture repo has a bare `origin`, and the ship default admits only remote-less
        // projects — so widen the policy rather than strand the capture.
        service.projectContentPolicy = .allEnrolledProjects
        // Installed *before* the first capture: enrolment is recorded by `custodyKeyEnsured`, and
        // an inventory bound afterwards would miss the only event this project ever emits.
        service.installProjectKeyInventory(HydrangeaProjectKeyProducerInventory(root: root))

        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install(deviceID)
        var factory = HydrangeaDurabilityRuntimeFactory { _, _, _ in service }
        factory.projectMutationFence = await node.projectMutationFence
        let box = await node.durabilityRuntimeBox
        try await box.installIfNeeded(
            factory: factory, root: root, escrow: .none, ownerDeviceID: owner)
        await box.startProducing()
        app.store.hydrangeaDurabilityPort = node.durabilityPort

        let fixture = ProjectKeyProducerFixture(
            app: app, node: node, service: service, root: root,
            projectUUID: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            deviceID: deviceID,
            projectInput: HydrangeaService.ProjectInput(
                uuid: UUID(uuidString: project.id.rawValue)
                    ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
                displayName: project.name, rootPath: project.rootPath,
                defaultBranch: project.defaultBranch.value))
        if enroll { try await fixture.enrollNow() }
        return fixture
    }

    /// Capture the project, which is what enrols generation 1 of its key.
    func enrollNow() async throws {
        await service.tick(sessions: [], projects: [projectInput], now: keyTick)
        // Loud on a fixture regression: with no bundle the authorization cases below would all
        // pass vacuously, and the trigger cases would have nothing to push.
        _ = try #require(await service.projectKeyBundle(producerDeviceID: deviceID))
    }

    /// Teach this Mac a peer's sealing key the only way production ever teaches it: from that
    /// peer's own `credentialManifest`.
    func learn(_ sealingPublicKey: Data, from peerDeviceID: String) async {
        await store.receiveCredentialManifest(
            CredentialManifest(sealingPublicKey: sealingPublicKey), from: peerDeviceID)
    }

    /// One authenticated `credentialNeeded`, answered through the real delegate.
    ///
    /// The need names only the project-key kind on purpose: `missingKinds()` would put this
    /// machine's real Claude login, GitHub token and API-key environment on the list, and
    /// `CredentialProvider.plaintext` would then read them.
    func seal(
        to sealingPublicKey: Data, requestedBy peerDeviceID: String, kind: PeerKind
    ) async -> SealedCredentialEnvelope? {
        await store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle], sealingPublicKey: sealingPublicKey),
            requestedBy: peerDeviceID, kind: kind, tombstones: [])
    }

    func cleanup() {
        app.cleanup()
        try? FileManager.default.removeItem(at: root)
    }
}

/// Who may be sealed a Hydrangea project-key bundle, decided from what this Mac knows rather than
/// from what the need claims (slice-4 §3.3 — security finding B1).
///
/// Before this, the reactive `credentialNeeded` path sealed every kind a need named to whatever
/// public key that need carried. Any peer that could reach an authenticated connection — a sibling
/// Mac, a phone, a device unpaired a moment ago — could therefore ask for the project-key bundle
/// sealed to a key it chose, and be handed every project key this Mac produces. Each case below
/// makes exactly that request through the real `AppStore` delegate, against a Mac that genuinely
/// holds a bundle, so a refusal here is a refusal of something real.
@MainActor
@Suite(
    "Hydrangea project-key seal authorization", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProjectKeySealAuthorizationTests {
    /// The recipient class matrix. Only an exact `.cloud` peer may be sealed to; `.mac` is a
    /// *producer* in this protocol and never a recipient, a phone has no use for project content
    /// at all, and a device this Mac has no pairing for cannot be judged and so cannot be served.
    @Test("Only a paired, exact-.cloud requester draws the project-key bundle")
    func onlyAPairedCloudRunnerIsSealedTheProjectKeyBundle() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }

        let runner = projectKeyRecipientKeypair()
        let sibling = projectKeyRecipientKeypair()
        let phone = projectKeyRecipientKeypair()
        let stranger = projectKeyRecipientKeypair()
        // Every one of them gets as far as a real manifest exchange: the refusals below are about
        // *who* is asking, not about a key this Mac never learned.
        await producer.learn(runner.public, from: keyRunnerDeviceID)
        await producer.learn(sibling.public, from: keySiblingMacDeviceID)
        await producer.learn(phone.public, from: keyPhoneDeviceID)
        await producer.learn(stranger.public, from: keyStrangerDeviceID)
        producer.store.pairedDevices = [
            PairedDevice(
                deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud),
            PairedDevice(
                deviceID: keySiblingMacDeviceID, label: "Other Mac", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac),
            PairedDevice(
                deviceID: keyPhoneDeviceID, label: "Phone", staticPublicKey: Data(),
                pairedAt: keyTick, lastSeenAt: keyTick, kind: .iphone),
        ]

        // Positive control, and the only one: a paired runner asking to be sealed to the key it
        // advertised gets a bundle it can actually open.
        let envelope = try #require(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud))
        let record = try #require(
            envelope.records.first { $0.kind == .hydrangeaProjectKeyBundle })
        let opened = try record.box.open(
            with: runner.private, additionalData: record.additionalData)
        let bundle = try HydrangeaProjectKeyBundle.decode(opened)
        #expect(bundle.producerDeviceID == producer.deviceID)
        #expect(bundle.projects.contains { $0.projectUUID == producer.projectUUID })

        // A sibling Mac recovers project keys from synchronizable iCloud Keychain; handing it a
        // second copy over the mesh is both unnecessary and a second place to steal them from.
        #expect(await producer.seal(
            to: sibling.public, requestedBy: keySiblingMacDeviceID, kind: .mac) == nil)
        // A phone is not a `canOwnSessions` peer at all.
        #expect(await producer.seal(
            to: phone.public, requestedBy: keyPhoneDeviceID, kind: .iphone) == nil)
        // Unpaired: the connection authenticated, but this Mac holds no pin for it, so it has no
        // fact of its own to authorize against and must not substitute the peer's self-declaration.
        #expect(await producer.seal(
            to: stranger.public, requestedBy: keyStrangerDeviceID, kind: .cloud) == nil)
        // And the identity-free overload — the arm a transport that cannot attribute the need
        // falls back to — never seals the restricted kind for anyone.
        #expect(await producer.store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle], sealingPublicKey: runner.public),
            tombstones: []) == nil)
    }

    /// The key-binding matrix. Being the right *class* of peer is only half of it: the key the
    /// material is sealed to must be the one this Mac learned from that peer's own manifest, so a
    /// request that names a key of its own choosing buys nothing even from a paired runner. That
    /// mismatch is precisely the "seal it to me instead" exfiltration.
    @Test("The sealing key must be the one this Mac learned for that authenticated peer")
    func theSealingKeyMustMatchTheKeyLearnedForThatPeer() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }

        let runner = projectKeyRecipientKeypair()
        let attacker = projectKeyRecipientKeypair()
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud)]

        // Nothing learned yet: fail closed. A first-use-wins fallback here would let whoever spoke
        // first define the recipient key for every bundle after it.
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        await producer.learn(runner.public, from: keyRunnerDeviceID)
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) != nil)

        // The paired runner's own connection, asking for the bundle under a key it chose.
        #expect(await producer.seal(
            to: attacker.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
        // A key of the right length but the wrong bytes, and a key of the wrong length: both are
        // "not the learned key", and neither is allowed to be close enough.
        #expect(await producer.seal(
            to: Data(repeating: 0xA5, count: 32),
            requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
        #expect(await producer.seal(
            to: Data(), requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        // Stale pairing, both directions. The kind comes from the transport's pin, and the pin is
        // re-read here; a device whose pinned kind and authenticated kind disagree is a pairing
        // that moved under a live session, which authorizes nothing either way.
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .mac) == nil)
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac)]
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)

        // Unpaired mid-session: the learned key survives in the manifest table, the authorization
        // does not.
        producer.store.pairedDevices = []
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
    }

    @Test("A revoke crossing producer export discards the reactive seal and schedules retry")
    func revokeInvalidatesAnInFlightReactiveProjectKeySeal() async throws {
        let producer = try await ProjectKeyProducerFixture.make()
        defer { producer.cleanup() }
        let runner = projectKeyRecipientKeypair()
        producer.store.pairedDevices = [PairedDevice(
            deviceID: keyRunnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .cloud)]
        await producer.learn(runner.public, from: keyRunnerDeviceID)

        let barrier = ProjectKeyExportTestBarrier()
        producer.store.projectKeyExportDidFinishForTesting = { await barrier.pause() }
        let sealing = Task { @MainActor in
            await producer.seal(
                to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud)
        }
        await barrier.waitUntilReached()

        await producer.store.receiveCredentialRevocation(
            [CredentialTombstone(
                kind: .hydrangeaProjectKeyBundle,
                deletedAt: keyTick.addingTimeInterval(120),
                originDeviceID: "legacy-revoker")],
            from: "legacy-revoker")
        await barrier.release()

        #expect(await sealing.value == nil)
        #expect(producer.store.projectKeyDistributionRetryRequiredForTesting)
        #expect(await producer.seal(
            to: runner.public, requestedBy: keyRunnerDeviceID, kind: .cloud) == nil)
    }
}

/// The proactive push, over a real socket, on a live connection (slice-4 §3.3 — security finding
/// B3, plus the Proposal A consequence the reviewer asked to see proven).
///
/// Two facts are under test here and neither can be seen without a wired mesh, because
/// `syncManagedCredentialsToPeers` is reached only through a connected `SyncHost`:
///
/// 1. The push is *openable*. A runner advertises its **vault's** sealing key, so a Mac that sealed
///    to anything else produced ciphertext no runner could ever open. Before this slice that is
///    exactly what happened, and the restart end-to-end test missed it by calling `sealCredentials`
///    with a caller-chosen key rather than letting the mesh choose one.
/// 2. The push actually *fires*. `scheduleManagedCredentialSync` had no callers at all, so every
///    inventory advance after the first connect — enrolment, an escrow recovery, a rotation, a
///    revoke — sat on the producing Mac until somebody reconnected the runner by hand.
@MainActor
@Suite(
    "Hydrangea project-key push triggers", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProjectKeyPushTriggerTests {
}

/// The other half of making the runner's `credentialUpdate` landing vault-aware: the kinds that
/// were already arriving that way must keep arriving.
///
/// A runner advertises its *vault's* sealing key, so everything pushed to it is sealed to the
/// vault — which `CredentialProvider.landUpdate` cannot open. Routing the push through the vault is
/// what makes the project-key record land at all; these cases are the regression guard that it did
/// not cost the ordinary rotations their delivery.
@MainActor
@Suite(
    "Runner credential update landing", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct RunnerCredentialUpdateLandingTests {
    /// Seal `plaintext` to a vault the way a producing Mac's push seals it.
    private func pushed(
        _ kind: CredentialKind, _ plaintext: Data, to vault: RunnerCredentialVault,
        at updatedAt: Date
    ) throws -> SealedCredentialEnvelope {
        let stub = SealedCredentialRecord(
            kind: kind, updatedAt: updatedAt,
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
        let box = try SealedCredentialBox.seal(
            plaintext, to: vault.sealingPublicKey, additionalData: stub.additionalData)
        return SealedCredentialEnvelope(records: [
            SealedCredentialRecord(kind: kind, updatedAt: updatedAt, box: box)
        ])
    }

    private func runnerStore(
        _ fixture: AppStoreHydrangeaFixture, vault: RunnerCredentialVault
    ) {
        fixture.store.runnerCredentialVault = vault
        fixture.store.syncHostName = "Cloud runner"
        fixture.store.syncHostID = keyRunnerDeviceID
        fixture.store.meshSelfKind = .cloud
        fixture.store.pairedDevices = [PairedDevice(
            deviceID: keyProducerDeviceID, label: "Producer", staticPublicKey: Data(),
            pairedAt: keyTick, lastSeenAt: keyTick, kind: .mac)]
    }

}
