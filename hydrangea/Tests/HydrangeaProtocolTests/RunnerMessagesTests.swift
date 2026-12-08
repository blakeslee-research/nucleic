import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Wire + crypto contracts for the Hydrangea runner (docs/HYDRANGEA_RUNNER.md §5–6):
/// intelligence delegation, the sealed credential mesh, and the refresh-lease arbitration.
@Suite struct RunnerMessagesTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    // MARK: Capability flags (additive, decode-defaulted)

    // MARK: Welcome.hostKind (a runner declares itself .cloud)

    // MARK: Envelope wiring

    // MARK: Mesh AFM queue vocabulary (item 6)

    @Test func projectKeyBundleEncodingIsCanonicalAndRoundTrips() throws {
        let lowUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let highUUID = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        let zeroKey = Data(repeating: 0, count: 32)
        let oneKey = Data(repeating: 1, count: 32)
        let bundle = HydrangeaProjectKeyBundle(
            producerDeviceID: "producer-a",
            producerRevision: 7,
            revisedAt: Date(timeIntervalSinceReferenceDate: 40),
            projects: [
                HydrangeaProjectKeyBundle.Project(
                    projectUUID: highUUID,
                    generations: [
                        .init(generation: 2, keyBytes: oneKey),
                        .init(generation: 1, keyBytes: zeroKey),
                    ],
                    activeGeneration: 2,
                    revisedAt: Date(timeIntervalSinceReferenceDate: 30)),
                HydrangeaProjectKeyBundle.Project(
                    projectUUID: lowUUID,
                    generations: [.init(generation: 1, keyBytes: zeroKey)],
                    activeGeneration: 1,
                    revisedAt: Date(timeIntervalSinceReferenceDate: 20)),
            ])

        let expected = Data(#"{"producerDeviceID":"producer-a","producerRevision":7,"projects":[{"activeGeneration":1,"generations":[{"generation":1,"keyBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}],"projectUUID":"00000000-0000-0000-0000-000000000001","revisedAt":20},{"activeGeneration":2,"generations":[{"generation":1,"keyBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="},{"generation":2,"keyBytes":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="}],"projectUUID":"FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF","revisedAt":30}],"revisedAt":40,"v":1}"#.utf8)
        let encoded = try bundle.encoded()
        #expect(encoded == expected)
        let decoded = try HydrangeaProjectKeyBundle.decode(encoded)
        #expect(decoded == bundle)
        #expect(try decoded.encoded() == encoded)
    }

    @Test func projectKeyBundleRejectsInvalidCanonicalFields() throws {
        let uuid = "00000000-0000-0000-0000-000000000001"
        let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let duplicateProject = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":1,"revisedAt":1,
             "projects":[
               {"projectUUID":"\(uuid)","generations":[{"generation":1,"keyBytes":"\(key)"}],
                "activeGeneration":1,"revisedAt":1},
               {"projectUUID":"\(uuid)","generations":[{"generation":1,"keyBytes":"\(key)"}],
                "activeGeneration":1,"revisedAt":1}]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.self) {
            try HydrangeaProjectKeyBundle.decode(duplicateProject)
        }

        let duplicateGeneration = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":1,"revisedAt":1,
             "projects":[{"projectUUID":"\(uuid)","generations":[
               {"generation":1,"keyBytes":"\(key)"},
               {"generation":1,"keyBytes":"\(key)"}],
               "activeGeneration":1,"revisedAt":1}]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.self) {
            try HydrangeaProjectKeyBundle.decode(duplicateGeneration)
        }

        let zeroGeneration = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":1,"revisedAt":1,
             "projects":[{"projectUUID":"\(uuid)",
               "generations":[{"generation":0,"keyBytes":"\(key)"}],
               "activeGeneration":1,"revisedAt":1}]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.self) {
            try HydrangeaProjectKeyBundle.decode(zeroGeneration)
        }

        let shortKey = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":1,"revisedAt":1,
             "projects":[{"projectUUID":"\(uuid)",
               "generations":[{"generation":1,"keyBytes":"AA=="}],
               "activeGeneration":1,"revisedAt":1}]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.self) {
            try HydrangeaProjectKeyBundle.decode(shortKey)
        }
    }

    /// Revision 0 is the producer inventory's "nothing recorded yet" sentinel; no exported bundle,
    /// empty or nonempty, may carry it. The codec rejects it in both directions so no such record
    /// can be constructed on the wire or in memory.
    @Test func projectKeyBundleRejectsProducerRevisionZeroUnconditionally() throws {
        let uuid = "00000000-0000-0000-0000-000000000001"
        let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let zeroRevision = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":0,"revisedAt":1,
             "projects":[{"projectUUID":"\(uuid)",
               "generations":[{"generation":1,"keyBytes":"\(key)"}],
               "activeGeneration":1,"revisedAt":1}]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidProducerRevision(0)) {
            try HydrangeaProjectKeyBundle.decode(zeroRevision)
        }

        let inMemory = HydrangeaProjectKeyBundle(
            producerDeviceID: "producer",
            producerRevision: 0,
            revisedAt: Date(timeIntervalSinceReferenceDate: 1),
            projects: [
                HydrangeaProjectKeyBundle.Project(
                    projectUUID: UUID(uuidString: uuid)!,
                    generations: [.init(generation: 1, keyBytes: Data(repeating: 0, count: 32))],
                    activeGeneration: 1,
                    revisedAt: Date(timeIntervalSinceReferenceDate: 1)),
            ])
        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidProducerRevision(0)) {
            try inMemory.encoded()
        }

        // Empty does not make the sentinel a deliverable bundle.
        let empty = Data("""
            {"v":1,"producerDeviceID":"producer","producerRevision":0,"revisedAt":1,
             "projects":[]}
            """.utf8)
        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidProducerRevision(0)) {
            try HydrangeaProjectKeyBundle.decode(empty)
        }
    }

    @Test func credentialVerbsRoundTripThroughEnvelope() throws {
        let need = WireCredentialNeed(
            kinds: [.claudeOAuth, .grokAuth, .githubToken],
            sealingPublicKey: Data(repeating: 7, count: 32))
        #expect(try roundTrip(HostMsg.credentialNeeded(need)) == .credentialNeeded(need))

        let manifest = CredentialManifest(
            records: [
                CredentialRecordDescriptor(
                    kind: .codexAuth, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    provenanceDeviceID: "dev-a")
            ],
            leases: [
                CredentialRefreshLease(
                    kind: .claudeOAuth, holderDeviceID: "dev-a",
                    acquiredAt: Date(timeIntervalSince1970: 1_700_000_000),
                    expiresAt: Date(timeIntervalSince1970: 1_700_003_600))
            ])
        #expect(try roundTrip(ClientMsg.credentialManifest(manifest)) == .credentialManifest(manifest))

        let record = SealedCredentialRecord(
            kind: .githubToken, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            box: SealedCredentialBox(
                ephemeralPublicKey: Data(repeating: 1, count: 32),
                ciphertext: Data(repeating: 2, count: 48)))
        let envelope = SealedCredentialEnvelope(records: [record])
        #expect(try roundTrip(ClientMsg.credentialProvision(envelope)) == .credentialProvision(envelope))
        #expect(try roundTrip(HostMsg.credentialUpdate(envelope)) == .credentialUpdate(envelope))
    }

    // MARK: Remote project creation (CLOUD_RUNTIME §4.3)

    // MARK: Create-project acquisition forms (slice 3 §2.3)

    private static let materializePin = HydrangeaMaterializationPin(
        sourceDeviceID: "device-origin",
        projectUUID: UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!,
        history: HydrangeaPinnedHead(
            projectUUID: UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!,
            stream: .history, writerDeviceID: "device-origin",
            manifestID: "manifest-history", ownerGeneration: 4, snapshotSeq: 11,
            keyGeneration: 2),
        rootCheckout: HydrangeaPinnedHead(
            projectUUID: UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!,
            stream: .worktreeSnapshot, writerDeviceID: "device-origin",
            manifestID: "manifest-root", ownerGeneration: 4, snapshotSeq: 12,
            keyGeneration: 2),
        branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "deadbeef")],
        headBranch: "main", headTipSHA: "deadbeef")

    private static func materializeSource(
        acquisitionRequestID: String = "acq-1"
    ) -> WireHydrangeaMaterializeSource {
        WireHydrangeaMaterializeSource(
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "project-remote"), name: "Proj",
                rootCommitSHA: "deadbeef", normalizedRemote: "github.com/me/proj",
                defaultBranch: "main", cloneURL: "https://github.com/me/proj.git"),
            pin: materializePin,
            fallbackCloneURL: "https://github.com/me/proj.git",
            acquisitionRequestID: acquisitionRequestID,
            sourceCandidates: ["device-origin", "device-peer"])
    }

    @Test func sealedProjectKeyAdditionalDataBindsEveryField() {
        let uuid = Self.materializePin.projectUUID
        func aad(
            project: UUID? = nil, generation: UInt64 = 2, destination: String = "dest",
            source: String = "src", acquisition: String = "acq-1"
        ) -> Data {
            WireHydrangeaSealedProjectKey.additionalData(
                projectUUID: project ?? uuid, generation: generation,
                destinationDeviceID: destination, sourceDeviceID: source,
                acquisitionRequestID: acquisition)
        }
        let base = aad()
        #expect(base == aad())
        for variant in [
            aad(project: UUID()), aad(generation: 3), aad(destination: "other"),
            aad(source: "other"), aad(acquisition: "acq-2"),
        ] {
            #expect(variant != base)
        }
        // Length prefixes keep a boundary shift from colliding: "de"+"stsrc" ≠ "dest"+"src".
        #expect(aad(destination: "de", source: "stsrc") != aad(destination: "dest", source: "src"))
        // The UUID is canonicalized, so either spelling of the same project binds identically.
        #expect(base.range(of: Data(uuid.uuidString.lowercased().utf8)) != nil)
    }

    @Test func invalidCreateProjectFormsDecodeSoTheReceiverCanRejectThem() throws {
        // §2.3 makes neither-form, both-forms, an ID mismatch, and a nil materialization request
        // ID terminal *validation* errors at the receiver. The wire layer must therefore carry
        // them faithfully instead of throwing during decode — a decode throw would surface as a
        // transport error and lose the request correlation the receiver needs to report back.

        // Neither form: empty gitURL and no materialize block.
        let neither = WireCreateProjectRequest(gitURL: "", requestID: "req-1")
        let neitherBack = try roundTrip(neither)
        #expect(neitherBack.gitURL.isEmpty)
        #expect(neitherBack.materialize == nil)

        // Both forms: a nonempty gitURL alongside a materialize block.
        let both = WireCreateProjectRequest(
            gitURL: "git@github.com:me/proj.git", requestID: "acq-1",
            materialize: Self.materializeSource())
        let bothBack = try roundTrip(both)
        #expect(!bothBack.gitURL.isEmpty)
        #expect(bothBack.materialize != nil)

        // Mismatched correlation IDs.
        let mismatch = WireCreateProjectRequest(
            gitURL: "", requestID: "req-other",
            materialize: Self.materializeSource(acquisitionRequestID: "acq-1"))
        let mismatchBack = try roundTrip(mismatch)
        #expect(mismatchBack.requestID != mismatchBack.materialize?.acquisitionRequestID)

        // Nil request ID on a materialization request.
        let nilID = WireCreateProjectRequest(
            gitURL: "", materialize: Self.materializeSource())
        let nilIDBack = try roundTrip(nilID)
        #expect(nilIDBack.requestID == nil)
        #expect(nilIDBack.materialize != nil)
    }

    // MARK: Sealed boxes

    @Test func sealedBoxRoundTrips() throws {
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let secret = Data("{\"claudeAiOauth\":{\"accessToken\":\"abc\"}}".utf8)
        let aad = Data("claude-oauth".utf8)
        let box = try SealedCredentialBox.seal(
            secret, to: recipient.publicKey.rawRepresentation, additionalData: aad)
        let opened = try box.open(with: recipient, additionalData: aad)
        #expect(opened == secret)
    }

    @Test func sealedBoxRejectsWrongRecipient() throws {
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let interloper = Curve25519.KeyAgreement.PrivateKey()
        let box = try SealedCredentialBox.seal(
            Data("secret".utf8), to: recipient.publicKey.rawRepresentation)
        #expect(throws: SealedCredentialBox.SealedCredentialError.decryptFailed) {
            _ = try box.open(with: interloper)
        }
    }

    @Test func sealedBoxBindsAdditionalData() throws {
        // A box sealed as one credential kind must not open as another (replay-as-github-token).
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let box = try SealedCredentialBox.seal(
            Data("secret".utf8), to: recipient.publicKey.rawRepresentation,
            additionalData: SealedCredentialRecord(
                kind: .claudeOAuth, updatedAt: Date(), box: .init(ephemeralPublicKey: Data(), ciphertext: Data())
            ).additionalData)
        let wrongKindAAD = Data(CredentialKind.githubToken.rawValue.utf8)
        #expect(throws: SealedCredentialBox.SealedCredentialError.decryptFailed) {
            _ = try box.open(with: recipient, additionalData: wrongKindAAD)
        }
    }

    @Test func sealedBoxRejectsTamperedCiphertext() throws {
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let box = try SealedCredentialBox.seal(
            Data("secret".utf8), to: recipient.publicKey.rawRepresentation)
        var flipped = box.ciphertext
        flipped[flipped.count - 1] ^= 0x01
        let tampered = SealedCredentialBox(
            ephemeralPublicKey: box.ephemeralPublicKey, ciphertext: flipped)
        #expect(throws: SealedCredentialBox.SealedCredentialError.decryptFailed) {
            _ = try tampered.open(with: recipient)
        }
    }

    // MARK: Refresh-lease arbitration

    private func lease(
        holder: String, acquired: TimeInterval, expires: TimeInterval
    ) -> CredentialRefreshLease {
        CredentialRefreshLease(
            kind: .claudeOAuth, holderDeviceID: holder,
            acquiredAt: Date(timeIntervalSince1970: acquired),
            expiresAt: Date(timeIntervalSince1970: expires))
    }

    @Test func liveLeaseBeatsExpiredLease() {
        let now = Date(timeIntervalSince1970: 1_000)
        let dead = lease(holder: "a", acquired: 0, expires: 500)
        let live = lease(holder: "b", acquired: 600, expires: 2_000)
        #expect(CredentialRefreshLease.merged(dead, live, at: now)?.holderDeviceID == "b")
        #expect(CredentialRefreshLease.merged(live, dead, at: now)?.holderDeviceID == "b")
    }

    // MARK: Mesh-wide credential deletion (tombstones)

    private func stone(
        _ kind: CredentialKind, deletedAt: TimeInterval, origin: String = "dev-a"
    ) -> CredentialTombstone {
        CredentialTombstone(
            kind: kind, deletedAt: Date(timeIntervalSince1970: deletedAt), originDeviceID: origin)
    }

    @Test func tombstoneMergePicksLaterDeletion() {
        let early = stone(.claudeOAuth, deletedAt: 1_000, origin: "zzz")
        let late = stone(.claudeOAuth, deletedAt: 2_000, origin: "aaa")
        #expect(CredentialTombstone.merged(early, late) == late)
        #expect(CredentialTombstone.merged(late, early) == late)
        // Exact tie breaks by the lower origin id, both orders.
        let tieA = stone(.claudeOAuth, deletedAt: 1_000, origin: "aaa")
        #expect(CredentialTombstone.merged(early, tieA) == tieA)
        #expect(CredentialTombstone.merged(tieA, early) == tieA)
        // Set merge is per-kind.
        let other = stone(.codexAuth, deletedAt: 500)
        let merged = CredentialTombstone.merged([early, other], [late])
        #expect(merged.count == 2)
        #expect(merged.contains(late) && merged.contains(other))
    }

    // MARK: Shared freshness comparators (the phone reconciles with the Mac's exact rules)

}
